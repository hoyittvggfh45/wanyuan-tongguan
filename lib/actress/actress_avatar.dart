// 女优头像多地址兜底（2026-11-29 用户令「女优头像地址能不能
// 多地址，很多头像打不开」）。
//
// 查实账（2026-11-29，母库与瘦身库同构）：actresses.avatar
// 一列一地址，32,276 位女优里 26,305 位有地址（81.5%），只
// 两家图床——v.hersav.me 20,903 条、c0.jdbstatic.com 5,401
// 条。本机经代理小样本探活两家各 3 条全 200，但单张 9–13
// 秒（hersav 的 _hd 图约 350KB 一张），真机网络更差时单地
// 址一撞死就只剩占位。更硬的一条：jdbstatic 的字节带 XOR
// 加密，普通 Image.network 解不出——旧实现里名单卡、排行
// 榜、详情页演员卡全走 Image.network，这 5,401 人的头像在
// 那些位置**必然**打不开（只有走 JavdbImage 的两处能出）。
//
// 本文件给全应用一个共用入口：
// - 候选链：上次成功地址（缓存）→ 调用方给的地址（一般是
//   库里地址）→ JavDB 同名女优头像（现成 actors 接口按名
//   匹配）→ 潮流名册同名头像（现成 actors.json 按名匹配）；
//   每条 jdbstatic 地址后紧跟一条潮流同人镜像（潮流站自有
//   回落地址口径、全量名册实测 id 与图文件同名，见
//   chaoliuMirrorAvatarUrl）。候选只来自真实取数与站方自
//   有回落口径，不拼造地址、不编不存在的镜像域名。
// - 加载走字节通道（ContentHttp 取字节 → JavDB 解密判定
//   → 魔数校验），与 JavdbImage 同一条路：jdbstatic 能解、
//   hersav 透传；取不到、字节不是图、图组件解码失败都算
//   失败，自动换下一个候选，全失败才出占位。
// - 成功地址按女优归一名字落盘缓存（独立小存储，照
//   ActressLineCache 的做法，不写共享库本体），下次直用；
//   名单卡、女优页、轮播三处共用同一份成功账与进程内字节
//   缓存——一处验证成功的地址，别处直接用，不许各处各撞
//   一次运气（2026-11-29 真机证据：同一女优在两张截图里
//   一会儿出一会儿空，就是旧实现各卡各加载、败一次就当
//   没头像）。
// - 失败分两等（同上真机证据的口径）：瞬时失败（超时、
//   连接重置、5xx、回的不是图）先同地址重试一次，还败只
//   换下一个候选、**不记黑名单**（好地址不许被一时网络抖
//   动冤杀）；硬失败（HTTP 404/410、域名解析不到、图字节
//   本身解不出图）才记 6 小时黑名单，时限内不重撞（名单
//   一翻页几百张卡，不许每次进页面都重撞真死地址）。
import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory, File, SocketException;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'actress_adapter_http.dart';
import 'actress_json_fallback.dart' show normalizeActressJsonName;
import 'actress_javdb_api.dart' as fanren_javdb;
import 'actress_models.dart'
    show RosterPerson, actressNameKey, isLoadableAvatarUrl;
import 'actress_neon.dart';
import 'actress_roster_sources.dart';
import 'javdb_api.dart';

typedef AvatarStoreRead = Future<String?> Function();
typedef AvatarStoreWrite = Future<void> Function(String value);

/// 原始字节取数（未解密）：测试注入假实现，生产走 ContentHttp。
typedef AvatarRawFetch = Future<Uint8List> Function(String url);

/// 按名头像表取数：归一名字 → 头像地址（测试注入，生产走
/// JavDB actors 接口 / 潮流名册）。
typedef AvatarNameMapFetch = Future<Map<String, String>> Function();

/// 作品封面兜底取数：头像候选全失败后才调用，回该演员作品
/// 封面地址（居中裁切显示）。封面不记头像成功账/黑名单，
/// 不污染头像索引与负缓存（2027-01-01 用户令换链+封面兜底）。
typedef AvatarCoverFallback = Future<List<String>> Function();

/// 已整站死亡的头像图床（2027-01-01 实测 bcwni 系子域全连
/// 不上，全库 7962 张）：直接判定失效跳过，不白等超时，
/// 落到按名追加候选/作品封面兜底。
bool isDeadAvatarHostUrl(String url) {
  final host = Uri.tryParse(url.trim())?.host.toLowerCase() ?? '';
  return host == 'bcwni.com' || host.endsWith('.bcwni.com');
}

/// 头像字节处理：JavDB 加密字节先解密，再验图片魔数；不是
/// 图（盾页 HTML、坏字节、解密没对上）回 null，调用方据此
/// 判失败换下一个候选。
Uint8List? decodeAvatarBytes(Uint8List raw) {
  if (raw.isEmpty) return null;
  final decoded = javdbDecryptImageBytes(raw);
  return _looksLikeImage(decoded) ? decoded : null;
}

bool _looksLikeImage(Uint8List b) {
  if (b.length >= 3 && b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF) {
    return true; // JPEG
  }
  if (b.length >= 4 &&
      b[0] == 0x89 &&
      b[1] == 0x50 &&
      b[2] == 0x4E &&
      b[3] == 0x47) {
    return true; // PNG
  }
  if (b.length >= 4 &&
      b[0] == 0x47 &&
      b[1] == 0x49 &&
      b[2] == 0x46 &&
      b[3] == 0x38) {
    return true; // GIF8
  }
  if (b.length >= 12 &&
      b[0] == 0x52 &&
      b[1] == 0x49 &&
      b[2] == 0x46 &&
      b[3] == 0x46 &&
      b[8] == 0x57 &&
      b[9] == 0x45 &&
      b[10] == 0x42 &&
      b[11] == 0x50) {
    return true; // WebP
  }
  if (b.length >= 2 && b[0] == 0x42 && b[1] == 0x4D) return true; // BMP
  return false;
}

/// 头像成功/失败账：独立小存储（SharedPreferences 一个键的
/// JSON），不写进双边共享的合并库本体。后端可注入（测试用
/// 内存后端），生产走 SharedPreferences。全部操作串行、吞
/// 错：缓存读写坏了只当没缓存，绝不挡头像显示。
class ActressAvatarStore {
  ActressAvatarStore({
    AvatarStoreRead? read,
    AvatarStoreWrite? write,
    this.clock,
  }) : _read = read ?? _prefsRead,
       _write = write ?? _prefsWrite;

  static const storageKey = 'actress_avatar_store_v1';

  /// 成功账封顶（按最近成功时间淘汰最旧的）。
  static const maxGoodEntries = 800;

  /// 黑名单封顶（按到期时间淘汰最早到期的）。
  static const maxBadEntries = 1200;

  /// 失败地址黑名单时限：6 小时内不重撞。
  static const badTtlMs = 6 * 60 * 60 * 1000;

  final AvatarStoreRead _read;
  final AvatarStoreWrite _write;

  /// 时间源（测试可注入假时钟）；为空用系统时间。
  final DateTime Function()? clock;

  Future<void> _tail = Future.value();
  Map<String, ({String url, int at})>? _good;
  Map<String, int>? _bad;

  static Future<String?> _prefsRead() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(storageKey);
  }

  static Future<void> _prefsWrite(String value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(storageKey, value);
  }

  int get _nowMs => (clock?.call() ?? DateTime.now()).millisecondsSinceEpoch;

  Future<T> _serialized<T>(Future<T> Function() action) {
    final run = _tail.then((_) => action());
    _tail = run.then<void>((_) {}, onError: (_) {});
    return run;
  }

  Future<void> _ensureLoaded() async {
    if (_good != null) return;
    _good = {};
    _bad = {};
    try {
      final raw = await _read();
      if (raw == null || raw.isEmpty) return;
      final json = jsonDecode(raw);
      if (json is! Map) return;
      final good = json['good'];
      if (good is Map) {
        for (final entry in good.entries) {
          final row = entry.value;
          if (row is Map) {
            final url = row['u']?.toString() ?? '';
            final at = (row['t'] as num?)?.toInt() ?? 0;
            if (isLoadableAvatarUrl(url)) {
              _good![entry.key.toString()] = (url: url, at: at);
            }
          }
        }
      }
      final bad = json['bad'];
      if (bad is Map) {
        for (final entry in bad.entries) {
          final until = (entry.value as num?)?.toInt() ?? 0;
          if (until > 0) _bad![entry.key.toString()] = until;
        }
      }
    } catch (_) {
      _good = {};
      _bad = {};
    }
  }

  Future<void> _persist() async {
    try {
      await _write(
        jsonEncode({
          'good': {
            for (final entry in _good!.entries)
              entry.key: {'u': entry.value.url, 't': entry.value.at},
          },
          'bad': _bad,
        }),
      );
    } catch (_) {
      // 写不进只当没缓存。
    }
  }

  /// 某位女优上次真正加载成功的地址；没有回 null。
  Future<String?> goodUrlFor(String nameKey) => _serialized(() async {
    if (nameKey.isEmpty) return null;
    await _ensureLoaded();
    return _good![nameKey]?.url;
  });

  /// 当前还在黑名单时限内的地址集合（顺手清掉已过期的）。
  Future<Set<String>> badUrls() => _serialized(() async {
    await _ensureLoaded();
    final now = _nowMs;
    _bad!.removeWhere((_, until) => until <= now);
    return {..._bad!.keys};
  });

  /// 记一次加载成功：这位女优以后直用这个地址；该地址若在
  /// 黑名单里一并摘掉（它活过来了）。
  Future<void> recordGood(String nameKey, String url) => _serialized(() async {
    if (nameKey.isEmpty || !isLoadableAvatarUrl(url)) return;
    await _ensureLoaded();
    var changed = false;
    final existing = _good![nameKey];
    if (existing == null || existing.url != url) {
      _good![nameKey] = (url: url, at: _nowMs);
      changed = true;
    }
    if (_bad!.remove(url) != null) changed = true;
    if (_good!.length > maxGoodEntries) {
      final keysByAge = _good!.entries.toList()
        ..sort((a, b) => a.value.at.compareTo(b.value.at));
      for (final stale in keysByAge.take(_good!.length - maxGoodEntries)) {
        _good!.remove(stale.key);
      }
      changed = true;
    }
    if (changed) await _persist();
  });

  /// 记一次硬失败：地址进黑名单，时限内不再试它。只许硬
  /// 失败调用（判定口径在 ActressAvatarImage 的取数层）：
  /// 瞬时失败不许记进来，免得把好地址冤杀。
  Future<void> recordBad(String url) => _serialized(() async {
    if (!isLoadableAvatarUrl(url)) return;
    await _ensureLoaded();
    _bad![url] = _nowMs + badTtlMs;
    if (_bad!.length > maxBadEntries) {
      final keysByExpiry = _bad!.entries.toList()
        ..sort((a, b) => a.value.compareTo(b.value));
      for (final stale in keysByExpiry.take(_bad!.length - maxBadEntries)) {
        _bad!.remove(stale.key);
      }
    }
    await _persist();
  });
}

/// 潮流同人镜像地址：jdbstatic 头像 `/avatars/<两码>/<stem>`
/// 与潮流演员 id 同名——潮流名册全量实测（5,408 人）：id 与
/// 图文件 stem 一致 5,038 人，其余 370 人用的是共用无名占
/// 位图（/images/actor_unknow.jpg，不走 /avatars/ 路径、不
/// 在此列）；潮流站自有回落地址就是 `$webBase/jp/av/<id>.jpg`
/// （parseChaoliuRoster 既有口径，本批实测多例回 200 真图，
/// 含 jdbstatic 直连 403 的男优同人图）。故任意一条
/// jdbstatic 头像都能配出一条**不同图床**的候选；镜像站没
/// 这张图时回的是 HTML 页（200），魔数校验会拦下、不会冒
/// 充头像。非 jdbstatic 地址或路径不对的一律回 null。
String? chaoliuMirrorAvatarUrl(String url) {
  if (!javdbIsImageUrl(url)) return null;
  final uri = Uri.tryParse(url.trim());
  if (uri == null) return null;
  final segments = uri.pathSegments;
  if (segments.length != 3 || segments[0] != 'avatars') return null;
  final file = segments[2];
  final dot = file.lastIndexOf('.');
  if (dot <= 0) return null;
  final stem = file.substring(0, dot);
  if (stem.isEmpty) return null;
  return '${ChaoliuRosterSource.webBase}/jp/av/$stem.jpg';
}

/// 头像候选解析：候选链的组装与按名追加来源。生产单例共用
/// （JavDB/潮流按名表全进程只拉一次、多卡共享），测试可注
/// 入假的 store 与按名表。
class ActressAvatarResolver {
  ActressAvatarResolver({
    ActressAvatarStore? store,
    AvatarNameMapFetch? javdbMapFetch,
    AvatarNameMapFetch? chaoliuMapFetch,
  }) : store = store ?? ActressAvatarStore(),
       _javdbMapFetch = javdbMapFetch,
       _chaoliuMapFetch = chaoliuMapFetch;

  static final ActressAvatarResolver instance = ActressAvatarResolver();

  final ActressAvatarStore store;
  final AvatarNameMapFetch? _javdbMapFetch;
  final AvatarNameMapFetch? _chaoliuMapFetch;

  Future<Map<String, String>>? _javdbMap;
  Future<Map<String, String>>? _chaoliuMap;

  /// 首选候选：上次成功地址（未被拉黑）排第一，其后是调用
  /// 方给的地址；每条 jdbstatic 地址紧跟其潮流镜像候选
  /// （[chaoliuMirrorAvatarUrl]）；去重、只收「像能加载」
  /// 的、黑名单内的跳过（时限内不重撞——候选全被拉黑时返
  /// 回空表，组件直接出占位，等时限过了再试）。
  Future<List<String>> primaryCandidates({
    required String name,
    required List<String> urls,
  }) async {
    final bad = await store.badUrls();
    final out = <String>[];
    void add(String raw) {
      final url = raw.trim();
      if (!isLoadableAvatarUrl(url) || isDeadAvatarHostUrl(url)) return;
      if (bad.contains(url)) return;
      if (!out.contains(url)) out.add(url);
      final mirror = chaoliuMirrorAvatarUrl(url);
      if (mirror != null && !bad.contains(mirror) && !out.contains(mirror)) {
        out.add(mirror);
      }
    }

    final key = normalizeActressJsonName(name);
    if (key.isNotEmpty) {
      final good = await store.goodUrlFor(key);
      if (good != null) add(good);
    }
    for (final url in urls) {
      add(url);
    }
    return out;
  }

  /// 追加候选：JavDB 同名头像在前、潮流同名头像接后（按归
  /// 一名字精确匹配，对不上不硬塞）；排除已试过的与黑名单
  /// 内的。两张按名表都是懒拉、全进程共享一份、失败回空。
  Future<List<String>> lookupCandidates(
    String name, {
    Set<String> exclude = const {},
  }) async {
    final key = normalizeActressJsonName(name);
    if (key.isEmpty) return const [];
    final bad = await store.badUrls();
    final out = <String>[];
    void add(String? raw) {
      if (raw == null) return;
      final url = raw.trim();
      if (!isLoadableAvatarUrl(url) || isDeadAvatarHostUrl(url)) return;
      if (bad.contains(url) || exclude.contains(url)) return;
      if (!out.contains(url)) out.add(url);
      final mirror = chaoliuMirrorAvatarUrl(url);
      if (mirror != null &&
          !bad.contains(mirror) &&
          !exclude.contains(mirror) &&
          !out.contains(mirror)) {
        out.add(mirror);
      }
    }

    final javdb = await _javdbNameMap();
    add(javdb[key]);
    final chaoliu = await _chaoliuNameMap();
    add(chaoliu[key]);
    return out;
  }

  Future<Map<String, String>> _javdbNameMap() =>
      _javdbMap ??= _safeMap(_javdbMapFetch ?? _fetchJavdbNameMap);

  Future<Map<String, String>> _chaoliuNameMap() =>
      _chaoliuMap ??= _safeMap(_chaoliuMapFetch ?? _fetchChaoliuNameMap);

  Future<Map<String, String>> _safeMap(AvatarNameMapFetch fetch) async {
    try {
      return await fetch();
    } catch (_) {
      return const {};
    }
  }

  /// JavDB 按名表：现成 actors 接口前 3 页（与排行榜/轮播
  /// 同一取数口径），归一名字 → 头像地址，同名只留第一条。
  static Future<Map<String, String>> _fetchJavdbNameMap() async {
    final client = JavdbApiClient();
    final out = <String, String>{};
    for (var page = 1; page <= 3; page++) {
      final rows = await client.actors(page: page);
      if (rows.isEmpty) break;
      for (final actor in rows) {
        final key = normalizeActressJsonName(actor.name);
        if (key.isEmpty || !isLoadableAvatarUrl(actor.avatarUrl)) continue;
        out.putIfAbsent(key, () => actor.avatarUrl.trim());
      }
    }
    return out;
  }

  /// 潮流按名表：现成名册接口一页全量（actors.json），归一
  /// 名字 → 头像地址，同名只留第一条。
  static Future<Map<String, String>> _fetchChaoliuNameMap() async {
    final page = await ChaoliuRosterSource().fetchRosterPage(
      1,
      fetch: actressDefaultFetch(ContentHttp()),
    );
    final out = <String, String>{};
    for (final RosterPerson person in page.persons) {
      final key = normalizeActressJsonName(person.name);
      if (key.isEmpty || !isLoadableAvatarUrl(person.avatarUrl)) continue;
      out.putIfAbsent(key, () => person.avatarUrl.trim());
    }
    return out;
  }
}

/// 生产取字节：与 JavdbImage 同一条路（ContentHttp 取字节，
/// JavDB 图床带 Referer，20 秒超时）；解密判定在
/// [decodeAvatarBytes] 里做。
Future<Uint8List> _defaultRawFetch(String url) {
  return ContentHttp().getBytes(
    url,
    headers: javdbIsImageUrl(url)
        ? const {'Referer': '$javdbApiBase/'}
        : const {},
    timeout: const Duration(seconds: 20),
  );
}

/// 取回的字节解不出图（盾页 HTML、坏字节）：不是异常路
/// 径，单独标记，失败分类时按瞬时失败处理（盾是一时的）。
class _AvatarNotImage implements Exception {
  const _AvatarNotImage();
}

/// 硬失败判定：只有「地址本身没了/到不了」才算——HTTP
/// 404/410（ContentHttp 的失败文案带状态码）、域名解析失
/// 败（SocketException 的 Failed host lookup）。其余一律
/// 瞬时失败：超时、连接重置、5xx、403、回的不是图。
bool _isHardAvatarFailure(Object? error) {
  if (error == null || error is _AvatarNotImage) return false;
  if (error is SocketException) {
    return error.message.contains('Failed host lookup');
  }
  return RegExp(r'返回\s*(404|410)\b').hasMatch(error.toString());
}

/// 共用头像图：按候选链逐个试，第一个真解出图的用它并记
/// 成功账；单个候选的瞬时失败先同地址重试一次、硬失败才
/// 记黑名单（口径见文件头）；首选候选耗尽后按名字去
/// JavDB/潮流追加候选（[lookup] 关掉时不追加）；全失败
/// 显示 [placeholder]（加载中也显示它，与旧口径一致）。
/// 进程内字节缓存与 JavdbImage 同做法，按地址全应用共享。
class ActressAvatarImage extends StatefulWidget {
  const ActressAvatarImage({
    super.key,
    required this.name,
    required this.candidates,
    required this.placeholder,
    this.fit = BoxFit.cover,
    this.lookup = true,
    this.resolver,
    this.fetchBytes,
    this.coverFallback,
  });

  /// 女优名：成功账与按名追加候选都按它归一匹配。
  final String name;

  /// 调用方给的首选地址（一般是库里地址），可空。
  final List<String> candidates;

  /// 加载中/全失败时显示的占位（各调用点自己的样式）。
  final Widget placeholder;

  final BoxFit fit;

  /// 首选候选耗尽后要不要按名追加 JavDB/潮流候选。
  final bool lookup;

  /// 测试注入：候选解析器（带假 store/假按名表）。
  final ActressAvatarResolver? resolver;

  /// 测试注入：原始字节取数。
  final AvatarRawFetch? fetchBytes;

  /// 作品封面兜底：头像候选（含按名追加）全失败后才调用，
  /// 取该演员作品封面居中裁切显示；不记头像账。为空则全
  /// 失败出占位（旧口径）。
  final AvatarCoverFallback? coverFallback;

  static final _memoryCache = <String, Uint8List>{};
  static const _memoryCacheCap = 256;

  @override
  State<ActressAvatarImage> createState() => _ActressAvatarImageState();
}

class _ActressAvatarImageState extends State<ActressAvatarImage> {
  Uint8List? _bytes;
  String _currentUrl = '';
  bool _currentIsCover = false;
  List<({String url, bool cover})> _queue = const [];
  final _tried = <String>{};
  bool _primed = false;
  bool _lookupDone = false;
  bool _coverDone = false;
  int _run = 0;

  ActressAvatarResolver get _resolver =>
      widget.resolver ?? ActressAvatarResolver.instance;

  @override
  void initState() {
    super.initState();
    _restart();
  }

  @override
  void didUpdateWidget(ActressAvatarImage old) {
    super.didUpdateWidget(old);
    if (old.name != widget.name ||
        !_sameUrls(old.candidates, widget.candidates)) {
      _restart();
    }
  }

  static bool _sameUrls(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  void _restart() {
    _run++;
    _bytes = null;
    _currentUrl = '';
    _currentIsCover = false;
    _queue = const [];
    _tried.clear();
    _primed = false;
    _lookupDone = false;
    _coverDone = false;
    unawaited(_pump(_run));
  }

  Future<void> _pump(int run) async {
    if (!_primed) {
      _primed = true;
      final primary = await _resolver.primaryCandidates(
        name: widget.name,
        urls: widget.candidates,
      );
      if (!mounted || run != _run) return;
      _queue = [for (final url in primary) (url: url, cover: false)];
    }
    while (_queue.isNotEmpty) {
      final entry = _queue.removeAt(0);
      final url = entry.url;
      if (!_tried.add(url)) continue;
      _currentUrl = url;
      _currentIsCover = entry.cover;
      final cached = ActressAvatarImage._memoryCache[url];
      if (cached != null) {
        _show(run, url, cached, cover: entry.cover);
        return;
      }
      final decoded = await _loadWithRetry(run, url, cover: entry.cover);
      if (!mounted || run != _run) return;
      if (decoded != null) {
        _putMemory(url, decoded);
        _show(run, url, decoded, cover: entry.cover);
        return;
      }
    }
    if (!_lookupDone) {
      _lookupDone = true;
      if (widget.lookup && widget.name.trim().isNotEmpty) {
        final extra = await _resolver.lookupCandidates(
          widget.name,
          exclude: _tried,
        );
        if (!mounted || run != _run) return;
        if (extra.isNotEmpty) {
          _queue = [for (final url in extra) (url: url, cover: false)];
          unawaited(_pump(run));
          return;
        }
      }
    }
    if (!_coverDone) {
      _coverDone = true;
      final fallback = widget.coverFallback;
      if (fallback != null) {
        List<String> covers = const [];
        try {
          covers = await fallback();
        } catch (_) {
          covers = const [];
        }
        if (!mounted || run != _run) return;
        final usable = [
          for (final url in covers)
            if (isLoadableAvatarUrl(url.trim()) &&
                !isDeadAvatarHostUrl(url) &&
                !_tried.contains(url.trim()))
              url.trim(),
        ];
        if (usable.isNotEmpty) {
          _queue = [for (final url in usable) (url: url, cover: true)];
          unawaited(_pump(run));
          return;
        }
      }
    }
    // 候选全耗尽：占位继续显示（build 里 _bytes 为空即占位）。
  }

  /// 取一个候选地址（见文件头失败口径）：瞬时失败同地址
  /// 再试一次（短歇 600ms）；硬失败不重试、记黑名单；瞬
  /// 时失败两次都没成只回 null 换下一个候选，不记黑名单。
  Future<Uint8List?> _loadWithRetry(int run, String url, {bool cover = false}) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      if (attempt > 0) {
        await Future<void>.delayed(const Duration(milliseconds: 600));
        if (!mounted || run != _run) return null;
      }
      Object? error;
      Uint8List? decoded;
      try {
        final raw = await (widget.fetchBytes ?? _defaultRawFetch)(url);
        decoded = decodeAvatarBytes(raw);
        if (decoded == null) error = const _AvatarNotImage();
      } catch (e) {
        error = e;
      }
      if (decoded != null) return decoded;
      if (!mounted || run != _run) return null;
      if (_isHardAvatarFailure(error)) {
        // 封面兜底失败不记头像黑名单（封面不是头像地址）。
        if (!cover) unawaited(_resolver.store.recordBad(url));
        return null;
      }
      // 瞬时失败：循环回同地址再试一次（attempt 0 → 1）。
    }
    return null;
  }

  void _show(int run, String url, Uint8List bytes, {bool cover = false}) {
    if (!mounted || run != _run) return;
    // 封面兜底不记头像成功账：下次仍先试真头像（换链后能
    // 自动升回真头像），不把封面钉死成头像。
    if (!cover) {
      unawaited(
        _resolver.store.recordGood(normalizeActressJsonName(widget.name), url),
      );
    }
    setState(() => _bytes = bytes);
  }

  static void _putMemory(String url, Uint8List bytes) {
    final cache = ActressAvatarImage._memoryCache;
    cache[url] = bytes;
    while (cache.length > ActressAvatarImage._memoryCacheCap) {
      cache.remove(cache.keys.first);
    }
  }

  /// 图组件真解码失败（魔数过了但字节内容坏）：同地址重
  /// 取只会拿回同一份坏字节，按硬失败记黑名单、撤下，接
  /// 着试后面的候选——判定走组件错误回调，不
  /// 是只拼地址列表摆着。
  void _onDisplayError() {
    if (_bytes == null || _currentUrl.isEmpty) return;
    final url = _currentUrl;
    ActressAvatarImage._memoryCache.remove(url);
    if (!_currentIsCover) unawaited(_resolver.store.recordBad(url));
    setState(() => _bytes = null);
    unawaited(_pump(_run));
  }

  @override
  Widget build(BuildContext context) {
    final bytes = _bytes;
    if (bytes != null) {
      return Image.memory(
        bytes,
        fit: widget.fit,
        errorBuilder: (_, _, _) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _onDisplayError();
          });
          return SizedBox.expand(child: widget.placeholder);
        },
      );
    }
    return SizedBox.expand(child: widget.placeholder);
  }
}

// ── 凡人基点头像补全链 graft（整搬批切片 3）──────────────────
// 火蚁版（本文件上半）是「多地址候选链」口径；凡人基点另有一
// 套「缓存→库地址→同番号互补→JavDB 按名→首字占位」的即时
// 补全链（ActressAvatar 组件 + ActressAvatarCache + 预热），
// 凡人作品详情页演员区与头像链测试都建在它上面，整搬保留
// 并存：两套的缓存/存储互不相干，页面各用各的入口。
// 注意：本节的 JavdbApiClient 是凡人 jar 路线客户端
// （actress_javdb_api.dart，前缀 fanren_javdb），与本文件上
// 半从 javdb_api.dart 引入的火蚁版同名类不是一个类。

const actressAvatarLoadTimeout = Duration(seconds: 10);

/// 库里「有头像」的有效口径（2026-11-27 数据工全量点数
/// 对齐，AVATAR_AUDIT.md）：以下形态一律算「没有头像」——
/// 即时补链本地判定直接跳过第一级落 JavDB（不拿占位地址
/// 发请求白等一轮超时），预热照样排队：
/// - 空串；
/// - 站根地址 https://v.hersav.me/（13,770 条，实测 404，
///   根本不是图片路径）；
/// - JavDB 通用未知人图 c0.jdbstatic.com/images/
///   actor_unknow.jpg（370 条，图活但不是本人头像）；
/// - 相对路径（1 条，无域名拼不出完整地址）。
/// 全库实数：32,276 人里真头像 12,164 人、无有效头像
/// 20,112 人（62.31%）——「很多没有」主要是没填/占位，
/// 不是图死了（真头像抽样 120 条硬死 0、防盗链 403 约
/// 5.8% 全在 jdbstatic）；第一级的超时回退保留防个案。
bool actressAvatarUrlUsable(String url) {
  final text = url.trim();
  if (text.isEmpty) return false;
  if (!text.startsWith('http://') && !text.startsWith('https://')) {
    return false;
  }
  if (text == 'https://c0.jdbstatic.com/images/actor_unknow.jpg') {
    return false;
  }
  // bcwni 图床整站已死（2027-01-01 实测）：算没有头像，
  // 不发请求白等超时，直接落下一级/封面兜底。
  if (isDeadAvatarHostUrl(text)) return false;
  final uri = Uri.tryParse(text);
  if (uri != null &&
      uri.host == 'v.hersav.me' &&
      (uri.path.isEmpty || uri.path == '/') &&
      !uri.hasQuery) {
    return false;
  }
  return true;
}

/// 头像缓存键：演员归一化名（actressNameKey：去空白、小写）
/// ＋演员 id 双保险——同名不同人靠 id 分开，没 id 时退回纯
/// 名字键（本地库演员行没有 id，JavDB 演员有 id，取到后两
/// 个键都写、读时先 id 键后名字键）。
String actressAvatarCacheKey(String name, String id) {
  final raw = '${actressNameKey(name)}|${id.trim()}';
  return md5.convert(utf8.encode(raw)).toString();
}

/// 头像缓存更新通知（notifyListeners 是受保护成员，包一层）。
class ActressAvatarCacheNotifier extends ChangeNotifier {
  void bump() => notifyListeners();
}

/// 头像磁盘缓存：App 缓存目录 actress_avatars/，只进缓存、
/// **绝不回写女优库 .db**（库文件只读口径）。与剧照截帧缓
/// 存同法（缓存目录＋归一化 key、同步文件 IO）。上限 500
/// 个文件，超了按修改时间删最旧的。
class ActressAvatarCache {
  ActressAvatarCache({Future<Directory> Function()? directoryOf})
    : _directoryOf = directoryOf ?? _defaultDirectory;

  final Future<Directory> Function() _directoryOf;

  /// 任一头像落盘后 bump：还停在占位的 ActressAvatar 听见
  /// 后回头查缓存（预热补到时页面自动出图）。
  static final ActressAvatarCacheNotifier updates =
      ActressAvatarCacheNotifier();

  static const maxFiles = 500;

  static Future<Directory> _defaultDirectory() async {
    final base = await getApplicationCacheDirectory();
    final dir = Directory('${base.path}/actress_avatars');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return dir;
  }

  /// 读缓存：先 id 键、后纯名字键；命中回文件，没命中回 null。
  Future<File?> read(String name, {String id = ''}) async {
    try {
      final dir = await _directoryOf();
      if (id.trim().isNotEmpty) {
        final byId = File('${dir.path}/${actressAvatarCacheKey(name, id)}.jpg');
        if (byId.existsSync()) return byId;
      }
      final byName = File('${dir.path}/${actressAvatarCacheKey(name, '')}.jpg');
      return byName.existsSync() ? byName : null;
    } catch (_) {
      return null;
    }
  }

  /// 写缓存：id 已知时 id 键与纯名字键都写（两种读法都命中）。
  Future<void> write(
    String name, {
    String id = '',
    required Uint8List bytes,
  }) async {
    try {
      final dir = await _directoryOf();
      File(
        '${dir.path}/${actressAvatarCacheKey(name, '')}.jpg',
      ).writeAsBytesSync(bytes, flush: true);
      if (id.trim().isNotEmpty) {
        File(
          '${dir.path}/${actressAvatarCacheKey(name, id)}.jpg',
        ).writeAsBytesSync(bytes, flush: true);
      }
      _trim(dir);
      updates.bump();
    } catch (_) {
      // 落盘失败不挡显示（调用方手里还有字节可直接显示）。
    }
  }

  void _trim(Directory dir) {
    try {
      final files = dir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.jpg'))
          .toList();
      if (files.length <= maxFiles) return;
      files.sort(
        (a, b) => a.statSync().modified.compareTo(b.statSync().modified),
      );
      for (final file in files.take(files.length - maxFiles)) {
        file.deleteSync();
      }
    } catch (_) {}
  }
}

/// 头像字节取数（可注入，测试用假实现）：按演员名回图片字
/// 节与 JavDB 演员 id；取不到回 null。
typedef ActressAvatarBytesFetcher =
    Future<({Uint8List bytes, String actorId})?> Function(String name);

/// 远程取图覆盖（可注入，测试用假实现）：按地址回图片字
/// 节，取不到/失败回 null。不传时走生产路（ContentHttp 字
/// 节路＋图床解密，见 _ActressAvatarState._loadRemote）。
typedef ActressAvatarRemoteLoader = Future<Uint8List?> Function(String url);

/// 生产取数：JavDB 按名查演员（jar 路线客户端）→ 取头像图
/// （图床带 Referer、XOR 加密字节解密，与 B1 图片口径同）。
/// 查不到人/没头像/图拉不到都回 null，不抛错。
ActressAvatarBytesFetcher javdbAvatarBytesFetcher(
  fanren_javdb.JavdbApiClient client, {
  ContentHttp? http,
}) {
  final sharedHttp = http ?? ContentHttp();
  return (String name) async {
    try {
      final actor = await client
          .actorByName(name)
          .timeout(const Duration(seconds: 20));
      if (actor == null || actor.avatarUrl.isEmpty) return null;
      final raw = await sharedHttp.getRaw(
        actor.avatarUrl,
        headers: const {'Referer': 'https://javdb.com/'},
        timeout: actressAvatarLoadTimeout,
      );
      if (raw.statusCode < 200 || raw.statusCode >= 300) return null;
      final bytes = javdbIsImageUrl(actor.avatarUrl)
          ? javdbDecryptImageBytes(raw.bodyBytes)
          : raw.bodyBytes;
      if (bytes.isEmpty) return null;
      return (bytes: bytes, actorId: actor.id);
    } catch (_) {
      return null;
    }
  };
}

/// 演员头像（补全链组件，详情页演员区与演员库三列网格共用）：
/// 1. 本地缓存（预热/此前补过的）命中直接出；
/// 2. 本地库头像地址（本行）：取字节带 10 秒超时，超时/失败
///    判死落下一级——不许无限转圈（加载中只出静态首字占位，
///    不出转圈）；取到顺手落缓存；
/// 3. 同番号互补（只有详情页传）：本行没头像/占位/死址时，
///    用同番号其他行里同名演员的头像地址（详情页按归一化番
///    号查回），取到落缓存再出；
/// 4. JavDB 按演员名取头像（取数见 javdbAvatarBytesFetcher），
///    取到落缓存再出；
/// 5. 都没有：名字首字静态占位收尾，不转圈、不留空白块。
class ActressAvatar extends StatefulWidget {
  const ActressAvatar({
    super.key,
    required this.name,
    this.avatarUrl = '',
    this.sameCodeAvatarUrl = '',
    this.actorId = '',
    this.javdbClient,
    this.avatarFetcher,
    this.remoteLoader,
    this.cache,
    this.fit = BoxFit.cover,
    this.coverFallback,
  });

  final String name;

  /// 本地库里存的头像地址（第二级的外源，本行）。
  final String avatarUrl;

  /// 同番号互补头像地址（第三级的外源）：详情页按番号从本
  /// 地库其他同番号行查回的、同名演员的头像地址；网格等无
  /// 番号语境不传（默认空 = 这一级跳过）。
  final String sameCodeAvatarUrl;

  /// 演员 id（有就带，缓存键双保险用；本地库行没有可空）。
  final String actorId;
  final fanren_javdb.JavdbApiClient? javdbClient;

  /// 取数覆盖（测试注入）；不传时按 javdbClient 现造。
  final ActressAvatarBytesFetcher? avatarFetcher;

  /// 远程取图覆盖（测试注入）；不传时走生产 ContentHttp 路。
  final ActressAvatarRemoteLoader? remoteLoader;
  final ActressAvatarCache? cache;
  final BoxFit fit;

  /// 作品封面兜底（最后一级，JavDB 也没取到才轮到）：取该
  /// 演员作品封面居中裁切显示，不写头像缓存。
  final AvatarCoverFallback? coverFallback;

  @override
  State<ActressAvatar> createState() => _ActressAvatarState();
}

class _ActressAvatarState extends State<ActressAvatar> {
  static ContentHttp? _http;

  ActressAvatarCache get _cache => widget.cache ?? ActressAvatarCache();

  Uint8List? _bytes;
  File? _file;
  var _showingCover = false;
  var _generation = 0;
  var _resolving = false;

  /// 同番号地址在主链解析中途才到：先记下，主链收尾仍无图
  /// 时单独补跑同番号一级（见 _resolve 的 finally）。
  var _pendingSameCode = false;
  var _sameCodeResolving = false;

  @override
  void initState() {
    super.initState();
    ActressAvatarCache.updates.addListener(_onCacheUpdate);
    unawaited(_resolve());
  }

  @override
  void didUpdateWidget(ActressAvatar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.name != widget.name ||
        oldWidget.avatarUrl != widget.avatarUrl) {
      _bytes = null;
      _file = null;
      _showingCover = false;
      unawaited(_resolve());
      return;
    }
    // 同番号互补地址迟到（详情页后台查回晚于开页）：已出图
    // 的不降级替换；主链还在跑的记一笔、收尾补跑；已停在
    // 占位的单独补跑这一级。
    if (oldWidget.sameCodeAvatarUrl != widget.sameCodeAvatarUrl &&
        widget.sameCodeAvatarUrl.trim().isNotEmpty &&
        (_bytes == null || _showingCover) &&
        _file == null) {
      if (_resolving) {
        _pendingSameCode = true;
      } else {
        unawaited(_resolveSameCodeOnly());
      }
    }
  }

  @override
  void dispose() {
    ActressAvatarCache.updates.removeListener(_onCacheUpdate);
    _generation++;
    super.dispose();
  }

  void _onCacheUpdate() {
    // 预热/别处刚把我这张头像补进缓存、而我还停在占位：
    // 回头查一次缓存直接出图。
    if (_bytes == null && _file == null && !_resolving) {
      unawaited(_resolveFromCacheOnly());
    }
  }

  Future<void> _resolveFromCacheOnly() async {
    final file = await _cache.read(widget.name, id: widget.actorId);
    if (!mounted || file == null) return;
    setState(() => _file = file);
  }

  Future<void> _resolve() async {
    if (_resolving) return;
    _resolving = true;
    final generation = ++_generation;
    try {
      // 1) 本地缓存。
      final cached = await _cache.read(widget.name, id: widget.actorId);
      if (!mounted || generation != _generation) return;
      if (cached != null) {
        setState(() => _file = cached);
        return;
      }
      // 2) 本地库头像地址（本行）：先过有效口径（占位形态本
      // 地判定直接跳过、不发请求），有效的才取字节（10 秒
      // 超时，死地址落下一级）。
      final url = widget.avatarUrl.trim();
      if (actressAvatarUrlUsable(url)) {
        final bytes = await _loadRemote(url);
        if (!mounted || generation != _generation) return;
        if (bytes != null) {
          setState(() => _bytes = bytes);
          unawaited(
            _cache.write(widget.name, id: widget.actorId, bytes: bytes),
          );
          return;
        }
      }
      // 3) 同番号互补：本行没头像/占位/死址才轮到——同番号
      // 其他行里同名演员的头像地址（详情页查回传入）。
      if (await _loadSameCode(generation)) return;
      if (!mounted || generation != _generation) return;
      // 4) JavDB 按名取头像。
      final fetcher =
          widget.avatarFetcher ??
          javdbAvatarBytesFetcher(
            widget.javdbClient ?? fanren_javdb.JavdbApiClient(),
          );
      final found = await fetcher(widget.name);
      if (!mounted || generation != _generation) return;
      if (found != null) {
        setState(() => _bytes = found.bytes);
        unawaited(
          _cache.write(
            widget.name,
            id: found.actorId.isNotEmpty ? found.actorId : widget.actorId,
            bytes: found.bytes,
          ),
        );
        return;
      }
      // 5) 作品封面兜底：真头像全链失败才取封面居中裁切
      // 显示，不写头像缓存（换链/补头像后能升回真头像）。
      if (await _loadCoverFallback(generation)) return;
      if (!mounted || generation != _generation) return;
      // 6) 首字占位（build 里 _bytes/_file 都空即占位）。
    } catch (_) {
      // 任一级出错都收尾到占位，不把异常带上屏。
    } finally {
      _resolving = false;
      // 同番号地址在解析中途到的：主链没出图就补跑这一级。
      if (_pendingSameCode) {
        _pendingSameCode = false;
        if (mounted && _bytes == null && _file == null) {
          unawaited(_resolveSameCodeOnly());
        }
      }
    }
  }

  /// 同番号互补一级：地址先过有效口径（占位形态直接跳过、
  /// 不发请求），取到图落缓存再出、算命中；其余一律不命中。
  Future<bool> _loadSameCode(int generation) async {
    final url = widget.sameCodeAvatarUrl.trim();
    if (!actressAvatarUrlUsable(url)) return false;
    final bytes = await _loadRemote(url);
    if (!mounted || generation != _generation) return false;
    if (bytes == null) return false;
    setState(() {
      _bytes = bytes;
      _showingCover = false;
    });
    unawaited(_cache.write(widget.name, id: widget.actorId, bytes: bytes));
    return true;
  }

  /// 封面兜底一级：逐张试封面地址（死图床跳过），取到即
  /// 显示并标记 _showingCover（同番号真头像迟到可升级替换）。
  Future<bool> _loadCoverFallback(int generation) async {
    final fallback = widget.coverFallback;
    if (fallback == null) return false;
    List<String> covers;
    try {
      covers = await fallback();
    } catch (_) {
      return false;
    }
    for (final raw in covers) {
      final url = raw.trim();
      if (!actressAvatarUrlUsable(url)) continue;
      final bytes = await _loadRemote(url);
      if (!mounted || generation != _generation) return false;
      if (bytes == null) continue;
      setState(() {
        _bytes = bytes;
        _showingCover = true;
      });
      return true;
    }
    return false;
  }

  /// 同番号一级单独补跑（地址迟到、主链已收尾停在占位时）。
  Future<void> _resolveSameCodeOnly() async {
    if (_sameCodeResolving || _resolving) return;
    _sameCodeResolving = true;
    final generation = ++_generation;
    try {
      await _loadSameCode(generation);
    } catch (_) {
      // 补跑失败就停在占位，不把异常带上屏。
    } finally {
      _sameCodeResolving = false;
    }
  }

  /// 远程取图：统一走字节路（10 秒超时是硬线），JavDB 图床
  /// 字节解密。失败/超时/非 2xx 回 null。测试注入
  /// [ActressAvatar.remoteLoader] 时走注入路（同样回 null 表
  /// 失败）。
  Future<Uint8List?> _loadRemote(String url) async {
    final loader = widget.remoteLoader;
    if (loader != null) {
      try {
        return await loader(url);
      } catch (_) {
        return null;
      }
    }
    try {
      final http = _http ??= ContentHttp();
      final raw = await http.getRaw(
        url,
        headers: const {'Referer': 'https://javdb.com/'},
        timeout: actressAvatarLoadTimeout,
      );
      if (raw.statusCode < 200 || raw.statusCode >= 300) return null;
      if (raw.bodyBytes.isEmpty) return null;
      return javdbIsImageUrl(url)
          ? javdbDecryptImageBytes(raw.bodyBytes)
          : raw.bodyBytes;
    } catch (_) {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final bytes = _bytes;
    if (bytes != null) {
      return Image.memory(
        bytes,
        fit: widget.fit,
        errorBuilder: (context, error, stack) => _placeholder(),
      );
    }
    final file = _file;
    if (file != null) {
      return Image.file(
        file,
        fit: widget.fit,
        errorBuilder: (context, error, stack) => _placeholder(),
      );
    }
    return _placeholder();
  }

  /// 静态首字占位：不转圈、不留空白（加载中与最终无图同形）。
  Widget _placeholder() {
    return Container(
      color: Neon.surfaceHigh,
      alignment: Alignment.center,
      child: Text(
        widget.name.isEmpty ? '?' : widget.name.characters.first,
        style: TextStyle(color: Neon.text, fontSize: 22),
      ),
    );
  }
}

/// 预热取消句柄：页面退出时 cancel()——正在等的间隔定时器
/// 立即取消、队列收手，不阻塞页面切换、不留悬挂定时器。
class ActressAvatarPreheatHandle {
  bool _cancelled = false;
  Timer? _timer;
  Completer<void>? _waiter;

  bool get cancelled => _cancelled;

  void cancel() {
    _cancelled = true;
    _timer?.cancel();
    final waiter = _waiter;
    if (waiter != null && !waiter.isCompleted) waiter.complete();
  }

  Future<void> _delay(Duration duration) {
    if (_cancelled) return Future.value();
    final waiter = Completer<void>();
    _waiter = waiter;
    _timer = Timer(duration, () {
      if (!waiter.isCompleted) waiter.complete();
    });
    return waiter.future;
  }
}

/// 头像后台预热（第二层）：演员库打开、演员列表加载后调
/// 一次。策略（定版，回报同口径）：
/// - 排序：按作品数从高到低（热门先补），同名归一去重；
/// - 范围：只补「无有效头像」的演员（空/占位地址都算无，
///   见 actressAvatarUrlUsable；个别真地址死了走即时链的
///   超时回退，不在预热里逐个验死——成本太高）；
/// - 每轮上限 [perRound] 人（默认 20）：一次打开演员库最多
///   补 20 个，其余下次打开继续（缓存命中自动跳过，进度不
///   丢）；请求间隔 [interval]（默认 800 毫秒）节流，串行
///   低优先级，不抢界面请求；
/// - 缓存命中直接跳过、不外取；补到落 ActressAvatarCache
///   （与即时链同一份缓存、同一套 key），页面上的占位会经
///   缓存更新通知自动换图；
/// - 页面退出 cancel() 即停：不阻塞切换、不留悬挂定时器。
Future<void> actressAvatarPreheat({
  required List<({String name, int count})> candidates,
  required ActressAvatarBytesFetcher fetcher,
  ActressAvatarCache? cache,
  int perRound = 20,
  Duration interval = const Duration(milliseconds: 800),
  ActressAvatarPreheatHandle? handle,
}) async {
  final sharedCache = cache ?? ActressAvatarCache();
  final seen = <String>{};
  final queue = [
    for (final row in candidates)
      if (row.name.trim().isNotEmpty && seen.add(actressNameKey(row.name))) row,
  ]..sort((a, b) => b.count.compareTo(a.count));
  var done = 0;
  for (final row in queue) {
    if (handle?.cancelled ?? false) return;
    if (done >= perRound) return;
    // 缓存已有（此前补过/即时链落过）不外取、不占额度。
    if (await sharedCache.read(row.name) != null) continue;
    if (handle?.cancelled ?? false) return;
    try {
      final found = await fetcher(row.name);
      if (found != null) {
        await sharedCache.write(
          row.name,
          id: found.actorId,
          bytes: found.bytes,
        );
      }
    } catch (_) {
      // 单个失败跳过，不拖垮整轮。
    }
    done++;
    if (done < perRound && !(handle?.cancelled ?? false)) {
      if (handle != null) {
        await handle._delay(interval);
      } else {
        await Future.delayed(interval);
      }
    }
  }
}
