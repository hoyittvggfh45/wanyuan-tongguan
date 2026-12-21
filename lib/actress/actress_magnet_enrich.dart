import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'actress_adapter_repository.dart' show Pan115Gateway;
import 'actress_crosssite_probe.dart';
import 'actress_database.dart';
import 'actress_film_library.dart';
import 'actress_magnet_library.dart';
import 'actress_magnet_play.dart';
import 'actress_models.dart';
import 'javdb_api.dart';

/// 磁力作品番号关联与自动补全（2026-11-29 用户令）：磁力作品
/// 只要标题/主键里有番号，就自动关联同番号主库作品借封面、
/// 标题、演员；主库没有的去 JavDB 按番号搜封面标题；结果落
/// 本文件的小存储（SharedPreferences 单键 JSON，照线路缓存
/// 口径），**绝不写共享数据库本体**。同文件还承载详情页磁力
/// 线路的取链（按番号回库里捞这部作品自己的磁力地址）与点
/// 播启动器（P2P 直连第一路、115 离线兜底），供统一详情页
/// 接通磁力三腿——引擎与离线链都是现成的，本文件只做接线。
///
/// 磁力补位链尾（2026-11-30 演员库站点更新批）：本地磁力
/// 与 JavDB 磁力都空时的在线网页补位（javpk → 1wk）在
/// actress_magnet_web_sources.dart（WebMagnetSupplement），
/// 挂在作品详情页 _loadWebMagnetSupplement（JavDB 补充
/// 之后），不在本文件——本文件的补全链是封面/标题元数据
/// 链，与磁力地址链是两条，别混。

/// 一部磁力作品的番号：先看现成番号栏位（主键 slug 等，不
/// 是哈希才算数），再从标题里提（走全树统一的 extractAvId，
/// 归一口径与番号批一致，不另写一份）。提不出回 null。
String? magnetWorkCode({
  required String vodId,
  required String title,
  String rawCode = '',
}) {
  final raw = rawCode.trim();
  if (raw.isNotEmpty && !isMagnetHashText(raw)) return raw;
  return extractAvId(title: title, id: vodId) ??
      _magnetFallbackCodeFromTitle(title);
}

/// 列表卡上要显示的番号：栏位是哈希串时改用标题里提出来的
/// 真番号；都没有就空（卡片占位只印 NV，不许印哈希）。
String magnetCardDisplayCode({
  required String rawCode,
  required String title,
  String id = '',
}) {
  final raw = rawCode.trim();
  if (raw.isNotEmpty && !isMagnetHashText(raw)) return raw;
  return extractAvId(title: title, id: id) ??
      _magnetFallbackCodeFromTitle(title) ??
      '';
}

/// 磁力标题兜底提取（只补统一 extractAvId 的两个已知缺口，
/// 归一仍走共用键；命中后还要过本地行/JavDB 认亲才用得上，
/// 提错也只是查不到、不会显示错数据）：
/// ① 两位数字番号（CWPBD-09 类）：统一标准形要求 3–7 位
/// 数字，用户截图点名的 CWPBD-07/09 恰是两位——这里要求
/// 连字符必备、两端干净、前缀不在停用词（与 crosssite_
/// probe 的 _avIdStopPrefixes 同步维护）才认；
/// ② Tokyo-hot n0999 形：统一提取会误截成 HOT-0999，这里
/// 优先认 n 号原形。
const _magnetFallbackStopPrefixes = {
  'EP',
  'HD',
  'SD',
  'UHD',
  'FHD',
  'TV',
  'PV',
  'MV',
  'CD',
  'DVD',
  'BD',
  'AV',
  'ID',
  'URL',
  'MP',
};

String? _magnetFallbackCodeFromTitle(String title) {
  if (title.isEmpty) return null;
  final tokyoHot = RegExp(
    r'tokyo[-\s]?hot[-\s]+(n\d{3,4})',
    caseSensitive: false,
  ).firstMatch(title);
  if (tokyoHot != null) return tokyoHot.group(1)!.toUpperCase();
  final twoDigit = RegExp(
    r'([a-z]{2,7})-(\d{2})',
    caseSensitive: false,
  ).allMatches(title);
  for (final match in twoDigit) {
    if (match.start > 0 &&
        _isAlphanumericUnit(title.codeUnitAt(match.start - 1))) {
      continue;
    }
    if (match.end < title.length &&
        _isAlphanumericUnit(title.codeUnitAt(match.end))) {
      continue;
    }
    final prefix = match.group(1)!.toUpperCase();
    if (_magnetFallbackStopPrefixes.contains(prefix)) continue;
    return '$prefix-${match.group(2)}';
  }
  return null;
}

bool _isAlphanumericUnit(int code) =>
    (code >= 0x30 && code <= 0x39) ||
    (code >= 0x41 && code <= 0x5A) ||
    (code >= 0x61 && code <= 0x7A);

/// 补全到的一份真值：封面/标题/演员，全是关联或站点搜回来
/// 的真数据，没有就是空，绝不编造。
class MagnetEnrichRecord {
  const MagnetEnrichRecord({
    required this.codeKey,
    required this.codeDisplay,
    this.cover = '',
    this.title = '',
    this.actresses = const [],
    this.source = '',
    this.atMs = 0,
  });

  /// 正番号规范键（canonicalAvCodeKey），缓存主键。
  final String codeKey;

  /// 展示番号（原写法，如 CWPBD-07）。
  final String codeDisplay;
  final String cover;
  final String title;
  final List<String> actresses;

  /// 来源：'local'（主库同番号行）/ 'javdb'（在线搜）。
  final String source;
  final int atMs;

  bool get hasCover => cover.trim().isNotEmpty;

  Map<String, dynamic> toJson() => {
    'k': codeKey,
    'd': codeDisplay,
    'c': cover,
    't': title,
    'a': actresses,
    's': source,
    'at': atMs,
  };

  factory MagnetEnrichRecord.fromJson(Map<String, dynamic> json) =>
      MagnetEnrichRecord(
        codeKey: (json['k'] as String?) ?? '',
        codeDisplay: (json['d'] as String?) ?? '',
        cover: (json['c'] as String?) ?? '',
        title: (json['t'] as String?) ?? '',
        actresses: [
          for (final row in (json['a'] as List?) ?? const [])
            if (row != null) row.toString(),
        ],
        source: (json['s'] as String?) ?? '',
        atMs: (json['at'] as num?)?.toInt() ?? 0,
      );
}

/// 按番号补全的一路查询（本地关联 / 在线搜各一路）：查不到
/// 回 null，不许抛错挡列表。
typedef MagnetEnrichLookup =
    Future<MagnetEnrichRecord?> Function(String codeDisplay);

/// 本地关联（第一路）：回已导入库按番号取行，同番号主库行
/// （有封面、播放地址不是磁力的那行）优先——封面/标题/演员
/// 直接借它。磁力行自己也在返回里（没封面），挑不到有封面
/// 的行就回 null，让第二路在线搜接力。
Future<MagnetEnrichRecord?> magnetEnrichFromLocalDb(
  String codeDisplay, {
  ActressDatabase? database,
}) async {
  final service = FilmLibraryService(
    database: database ?? SqfliteActressDatabase.instance,
  );
  try {
    final entries = await service.entriesForCode(codeDisplay);
    MagnetEnrichRecord? best;
    var bestScore = 0;
    for (final entry in entries) {
      final pic = entry.vodPic.trim();
      if (pic.isEmpty) continue;
      final isMagnetLine = actressIsMagnetPlayUrl(entry.playUrl);
      final score = isMagnetLine ? 2 : 3;
      if (score <= bestScore) continue;
      bestScore = score;
      final title = entry.vodName.trim();
      best = MagnetEnrichRecord(
        codeKey: canonicalAvCodeKey(codeDisplay),
        codeDisplay: codeDisplay,
        cover: pic,
        title: isMagnetHashText(title) ? '' : title,
        actresses: [
          for (final part in entry.vodActor.split(RegExp(r'[,，、/]')))
            if (part.trim().isNotEmpty) part.trim(),
        ],
        source: 'local',
      );
    }
    return best;
  } catch (_) {
    return null;
  } finally {
    await service.close();
  }
}

/// 在线补全（第二路）：JavDB 按番号搜，命中（键集合认亲）
/// 取封面与标题。与详情页现行 JavDB 链同一个客户端。
Future<MagnetEnrichRecord?> magnetEnrichFromJavdb(
  String codeDisplay, {
  JavdbApiClient? client,
}) async {
  try {
    final movies = await (client ?? JavdbApiClient()).searchMovies(
      codeDisplay,
    );
    for (final movie in movies) {
      if (!avCodeKeysOverlap(movie.number, codeDisplay)) continue;
      final cover = movie.poster.trim();
      if (cover.isEmpty) continue;
      final title = movie.title.trim();
      return MagnetEnrichRecord(
        codeKey: canonicalAvCodeKey(codeDisplay),
        codeDisplay: codeDisplay,
        cover: cover,
        title: isMagnetHashText(title) ? '' : title,
        source: 'javdb',
      );
    }
    return null;
  } catch (_) {
    return null;
  }
}

/// 补全服务（2026-11-29 21:05 按需口径）：只在用户打开某
/// 一部作品时才查这一部（详情页 _enrichOpenedWork 入队），
/// 列表层永不触发获取；同番号在途去重、并发 2。先本地关
/// 联后在线搜，结果落小存储作覆盖层（读取优先于库原值、
/// 修过不再重取）；失败留痕并设重试下限（3 天内不重搜同
/// 一个死番号，失败满 3 次拉长到 30 天）。全部操作吞错。
class MagnetEnrichService extends ChangeNotifier {
  MagnetEnrichService({
    MagnetEnrichLookup? localLookup,
    MagnetEnrichLookup? onlineLookup,
    Future<SharedPreferences> Function()? prefsLoader,
    DateTime Function()? now,
  }) : _localLookup = localLookup ?? magnetEnrichFromLocalDb,
       _onlineLookup = onlineLookup ?? magnetEnrichFromJavdb,
       _prefsLoader = prefsLoader ?? SharedPreferences.getInstance,
       _now = now ?? DateTime.now;

  /// 生产单例（列表页共用一个队列与一份缓存）。
  static final MagnetEnrichService instance = MagnetEnrichService();

  static const _prefsKey = 'actress_magnet_enrich_v1';
  static const _maxRecords = 5000;
  static const _maxConcurrent = 2;

  final MagnetEnrichLookup _localLookup;
  final MagnetEnrichLookup _onlineLookup;
  final Future<SharedPreferences> Function() _prefsLoader;
  final DateTime Function() _now;

  final Map<String, MagnetEnrichRecord> _records = {};
  final Map<String, ({int fails, int lastMs})> _fails = {};
  final Set<String> _inFlight = {};
  final List<String> _queue = [];
  final Map<String, String> _queuedDisplay = {};
  final Map<String, List<Completer<MagnetEnrichRecord?>>> _waiters = {};
  bool _loaded = false;
  Future<void>? _loading;

  Future<void> _ensureLoaded() {
    if (_loaded) return Future.value();
    return _loading ??= () async {
      try {
        final prefs = await _prefsLoader();
        final raw = prefs.getString(_prefsKey);
        if (raw != null && raw.isNotEmpty) {
          final doc = jsonDecode(raw);
          if (doc is Map) {
            final records = doc['records'];
            if (records is Map) {
              for (final value in records.values) {
                if (value is Map) {
                  final record = MagnetEnrichRecord.fromJson(
                    Map<String, dynamic>.from(value),
                  );
                  if (record.codeKey.isNotEmpty) {
                    _records[record.codeKey] = record;
                  }
                }
              }
            }
            final fails = doc['fails'];
            if (fails is Map) {
              for (final entry in fails.entries) {
                final value = entry.value;
                if (value is Map) {
                  _fails[entry.key.toString()] = (
                    fails: (value['n'] as num?)?.toInt() ?? 1,
                    lastMs: (value['at'] as num?)?.toInt() ?? 0,
                  );
                }
              }
            }
          }
        }
      } catch (_) {
        // 缓存读不到只当没有缓存，补全照常现查。
      }
      _loaded = true;
      _loading = null;
      notifyListeners();
    }();
  }

  Future<void> _save() async {
    try {
      if (_records.length > _maxRecords) {
        final sorted = _records.values.toList()
          ..sort((a, b) => a.atMs.compareTo(b.atMs));
        for (final old in sorted.take(_records.length - _maxRecords)) {
          _records.remove(old.codeKey);
        }
      }
      final prefs = await _prefsLoader();
      await prefs.setString(
        _prefsKey,
        jsonEncode({
          'records': {
            for (final entry in _records.entries) entry.key: entry.value.toJson(),
          },
          'fails': {
            for (final entry in _fails.entries)
              entry.key: {'n': entry.value.fails, 'at': entry.value.lastMs},
          },
        }),
      );
    } catch (_) {
      // 写不进只丢这轮缓存，不挡任何事。
    }
  }

  bool _failIsFresh(String key) {
    final fail = _fails[key];
    if (fail == null) return false;
    final window = fail.fails >= 3
        ? const Duration(days: 30)
        : const Duration(days: 3);
    return _now().millisecondsSinceEpoch - fail.lastMs <
        window.inMilliseconds;
  }

  /// 同步取缓存（列表只读显示用，永不触发获取）：没加载完
  /// 先触发加载、回 null，加载完/补全完都会 notify，列表
  /// 重建时自然带上此前已修好的值。
  MagnetEnrichRecord? peekWork({
    required String vodId,
    required String title,
    String rawCode = '',
  }) {
    final code = magnetWorkCode(vodId: vodId, title: title, rawCode: rawCode);
    if (code == null) return null;
    return peekCode(code);
  }

  MagnetEnrichRecord? peekCode(String codeDisplay) {
    if (!_loaded) {
      unawaited(_ensureLoaded());
      return null;
    }
    return _records[canonicalAvCodeKey(codeDisplay)];
  }

  /// 入队（打开作品时才调）：有缓存/在途/失败未到期都直接
  /// 回，不重复搜。
  void enqueueWork({
    required String vodId,
    required String title,
    String rawCode = '',
  }) {
    final code = magnetWorkCode(vodId: vodId, title: title, rawCode: rawCode);
    if (code == null) return;
    enqueueCode(code);
  }

  void enqueueCode(String codeDisplay) {
    final key = canonicalAvCodeKey(codeDisplay);
    if (key.isEmpty) return;
    if (!_loaded) {
      unawaited(_ensureLoaded().then((_) => enqueueCode(codeDisplay)));
      return;
    }
    if (_records.containsKey(key)) return;
    if (_inFlight.contains(key) || _queuedDisplay.containsKey(key)) return;
    if (_failIsFresh(key)) return;
    _queue.add(key);
    _queuedDisplay[key] = codeDisplay;
    _pump();
  }

  /// 打开作品时按需补全这一部（21:05 按需口径的唯一获取
  /// 入口）：修过的直接回覆盖层缓存、不重取；失败未到期的
  /// 回 null 不重搜；其余入队并等这一部出结果（命中回记
  /// 录、两路都落空回 null）。
  Future<MagnetEnrichRecord?> resolveOnOpen(String codeDisplay) async {
    await _ensureLoaded();
    final key = canonicalAvCodeKey(codeDisplay);
    if (key.isEmpty) return null;
    final hit = _records[key];
    if (hit != null) return hit;
    if (_failIsFresh(key)) return null;
    final completer = Completer<MagnetEnrichRecord?>();
    _waiters.putIfAbsent(key, () => []).add(completer);
    enqueueCode(codeDisplay);
    // 入队被去重挡下（已在途时上面已登记等待者、会由那次
    // resolve 结算；既不在途也不在队列说明无从触发）兜底。
    if (!_inFlight.contains(key) && !_queuedDisplay.containsKey(key)) {
      _settleWaiters(key, null);
    }
    return completer.future;
  }

  void _settleWaiters(String key, MagnetEnrichRecord? record) {
    final waiters = _waiters.remove(key);
    if (waiters == null) return;
    for (final waiter in waiters) {
      if (!waiter.isCompleted) waiter.complete(record);
    }
  }

  void _pump() {
    while (_inFlight.length < _maxConcurrent && _queue.isNotEmpty) {
      final key = _queue.removeAt(0);
      final display = _queuedDisplay.remove(key) ?? key;
      _inFlight.add(key);
      unawaited(
        _resolve(key, display).whenComplete(() {
          _inFlight.remove(key);
          _pump();
        }),
      );
    }
  }

  Future<void> _resolve(String key, String codeDisplay) async {
    MagnetEnrichRecord? record;
    try {
      record = await _localLookup(codeDisplay);
    } catch (_) {
      record = null;
    }
    if (record == null) {
      try {
        record = await _onlineLookup(codeDisplay);
      } catch (_) {
        record = null;
      }
    }
    if (record != null && (record.hasCover || record.title.isNotEmpty)) {
      _records[key] = MagnetEnrichRecord(
        codeKey: key,
        codeDisplay: record.codeDisplay.isNotEmpty
            ? record.codeDisplay
            : codeDisplay,
        cover: record.cover,
        title: record.title,
        actresses: record.actresses,
        source: record.source,
        atMs: _now().millisecondsSinceEpoch,
      );
      _fails.remove(key);
    } else {
      final prev = _fails[key];
      _fails[key] = (
        fails: (prev?.fails ?? 0) + 1,
        lastMs: _now().millisecondsSinceEpoch,
      );
    }
    await _save();
    _settleWaiters(key, _records[key]);
    notifyListeners();
  }
}

/// 按番号回已导入库捞这部作品自己的全部磁力地址（详情页磁
/// 力线路的取链）：先按番号取行，再逐行取全量线路，只收磁
/// 力地址去重。查不到回空，不抛错。
Future<List<String>> localMagnetUrlsForCode(
  String code, {
  ActressDatabase? database,
  FilmLibraryService? service,
}) async {
  final own = service == null;
  final svc =
      service ??
      FilmLibraryService(
        database: database ?? SqfliteActressDatabase.instance,
      );
  try {
    final entries = await svc.entriesForCode(code);
    final urls = <String>{};
    final vodIds = <String>{};
    for (final entry in entries) {
      if (actressIsMagnetPlayUrl(entry.playUrl)) urls.add(entry.playUrl);
      if (entry.vodId.isNotEmpty) vodIds.add(entry.vodId);
    }
    for (final vodId in vodIds) {
      final lines = await svc.playUrlsFor(vodId);
      for (final line in lines) {
        if (line.isMagnet && line.url.isNotEmpty) urls.add(line.url);
      }
    }
    return urls.toList();
  } catch (_) {
    return const [];
  } finally {
    if (own) await svc.close();
  }
}

/// 磁力点播两路（2026-12-21 用户令推翻旧裁决 #8：去段德
/// 那边下载 APK 看别人怎么播放磁力、我们的数据库有磁力也
/// 要能播放）：第一路本机 P2P 边下边播（MagnetP2pEngine，
/// 详情页先试），本启动器是第二路 115 离线链回落；引擎不
/// 在/连不上才落到这里。

enum MagnetLineOutcomeKind { drive, failed }

/// 磁力点播一次的结论：落到 115 离线链（带原链结论）／
/// 不通（带中文原因）。
class MagnetLineOutcome {
  const MagnetLineOutcome._(this.kind, {this.driveOutcome, this.message = ''});

  factory MagnetLineOutcome.drive(
    MagnetPlayOutcome outcome, {
    String note = '',
  }) => MagnetLineOutcome._(
    MagnetLineOutcomeKind.drive,
    driveOutcome: outcome,
    message: note,
  );

  factory MagnetLineOutcome.failed(String message) =>
      MagnetLineOutcome._(MagnetLineOutcomeKind.failed, message: message);

  final MagnetLineOutcomeKind kind;
  final MagnetPlayOutcome? driveOutcome;

  /// 失败原因（中文，给用户看）。
  final String message;
}

/// 磁力点播启动器（115 回落路）：网关没接上回中文失败原
/// 因，不许默默失败。
class MagnetLineLauncher {
  MagnetLineLauncher({required this.gateway});

  final Pan115Gateway? gateway;

  Future<MagnetLineOutcome> play({
    required String code,
    required List<String> magnetUrls,
    void Function(String status)? onStatus,
  }) async {
    final magnets = [
      for (final url in magnetUrls)
        if (actressIsMagnetPlayUrl(url)) url,
    ];
    if (magnets.isEmpty) {
      return MagnetLineOutcome.failed('这部作品没有磁力链接');
    }
    if (gateway != null) {
      final outcome = await MagnetOfflinePlayFlow(
        gateway!,
      ).play(code: code, magnetUrls: magnets);
      return MagnetLineOutcome.drive(outcome);
    }
    return MagnetLineOutcome.failed('115 网盘还没接上，这部片暂时播不了');
  }
}
