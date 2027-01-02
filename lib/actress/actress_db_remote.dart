import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../auth/tg_group_auth.dart';
import '../services/fxp/plugin_market_store.dart';

/// 女优库双路（2026-12-15 用户令：加载和读取远程数据库都加上）。
///
/// 两条路意思不同、都保留：
/// - 加载（[ActressDbAccessMode.load]）：整包下载到本地激活，
///   走 actress_db_market 的自动加载/在线导入，之后全本地查，
///   最快、离线可用，代价是先下 100MB 级整包。
/// - 读取远程（[ActressDbAccessMode.remote]）：不下整包、不
///   导入，查询时只拉命中的分片（名单/女优作品/番号作品），
///   分片本地缓存、按版号失效；索引与整包同源同版生成
///   （tools/actress_remote_shards.py 从同一份 slim 库切分），
///   查到的就是库里那条，不另编数据。
/// - 自动（[ActressDbAccessMode.auto]，默认）：先远程读立即可
///   用，后台照常加载整包，加载完切本地；远程分片没发布/
///   拉不到时不挡加载路。
///
/// 远程分片协议 v1（与插件市场同仓 hoyittvggfh45/
/// fanren-apk-plugins 的 actress-remote/ 目录）：
/// - manifest.json：版号、计数、分类计数、分片清单（文件/
///   sha256/大小/条数）；
/// - roster.json.gz：女优名单 [cate_id, 名, 头像, 作品数]；
/// - works/<桶>.json.gz：作品全行（标题/封面/分类/标签/
///   剧照/女优名/播放线），按 vod_id 的 FNV-1a 哈希分
///   [ActressDbRemoteClient.workBuckets] 桶，番号精确查只拉
///   一桶；
/// - actress/<桶>.json.gz：女优→作品简行（vod_id/标题/
///   封面/分类），按 cate_id 哈希分
///   [ActressDbRemoteClient.actressBuckets] 桶。
/// 分片拉取走与市场同一组候选（raw 直连→加速前缀→
/// jsDelivr），拉到先验 sha256 再解压，缓存按
/// <版号>/<文件> 落盘，换版自动换目录、旧版目录清掉。

enum ActressDbAccessMode {
  auto('auto', '自动（双路）', '远程读取秒开不走进度，后台静默增量同步到本地，整包只手动加载'),
  load('load', '加载到本地', '整包下载激活后全本地查，最快、离线可用'),
  remote('remote', '远程读取', '不下整包、不导入，查询只拉命中的分片并缓存');

  const ActressDbAccessMode(this.id, this.label, this.description);

  final String id;
  final String label;
  final String description;

  static ActressDbAccessMode fromId(String? id) => values.firstWhere(
    (mode) => mode.id == id,
    orElse: () => ActressDbAccessMode.auto,
  );

  /// 本模式是否允许远程读。
  bool get allowsRemote => this != ActressDbAccessMode.load;

  /// 本模式是否自动加载整包。
  bool get allowsAutoLoad => this != ActressDbAccessMode.remote;
}

/// 双路模式存取（SharedPreferences 单键，默认自动双路）。
class ActressDbAccessModeStore {
  ActressDbAccessModeStore._();

  static const prefsKey = 'actress_db_access_mode_v1';

  static ActressDbAccessMode? _cached;

  static Future<ActressDbAccessMode> load() async {
    final cached = _cached;
    if (cached != null) return cached;
    try {
      final prefs = await SharedPreferences.getInstance();
      return _cached = ActressDbAccessMode.fromId(prefs.getString(prefsKey));
    } catch (_) {
      return ActressDbAccessMode.auto;
    }
  }

  static Future<void> save(ActressDbAccessMode mode) async {
    _cached = mode;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(prefsKey, mode.id);
    } catch (_) {}
  }

  @visibleForTesting
  static void resetForTest([ActressDbAccessMode? mode]) => _cached = mode;
}

/// 分片字节拉取（测试注入假件；生产走候选源 HTTP）。
typedef ActressRemoteFetcher = Future<List<int>> Function(Uri uri);

class ActressRemoteShardRef {
  const ActressRemoteShardRef({
    required this.file,
    required this.sha256,
    required this.size,
    required this.count,
  });

  final String file;
  final String sha256;
  final int size;
  final int count;

  factory ActressRemoteShardRef.fromJson(Map<String, dynamic> json) =>
      ActressRemoteShardRef(
        file: '${json['file'] ?? ''}',
        sha256: '${json['sha256'] ?? ''}'.toLowerCase(),
        size: (json['size'] as num?)?.toInt() ?? 0,
        count: (json['count'] as num?)?.toInt() ?? 0,
      );
}

class ActressRemoteManifest {
  const ActressRemoteManifest({
    required this.version,
    required this.works,
    required this.actresses,
    required this.playUrls,
    required this.categories,
    required this.roster,
    required this.workShards,
    required this.actressShards,
    required this.actressLarge,
  });

  final String version;
  final int works;
  final int actresses;
  final int playUrls;
  final List<({String name, int count})> categories;
  final ActressRemoteShardRef? roster;
  final Map<String, ActressRemoteShardRef> workShards;
  final Map<String, ActressRemoteShardRef> actressShards;

  /// 大女优（素人级）子分片：cate_id → (总数, 每 2000 部一片)。
  final Map<String, ({int count, List<ActressRemoteShardRef> shards})>
  actressLarge;

  factory ActressRemoteManifest.fromJson(Map<String, dynamic> json) {
    if ('${json['format'] ?? ''}' != 'actress_remote_shards') {
      throw const FormatException('远程数据库清单格式不对');
    }
    final counts = json['counts'] is Map
        ? Map<String, dynamic>.from(json['counts'] as Map)
        : const <String, dynamic>{};
    Map<String, ActressRemoteShardRef> shardsOf(String key) {
      final raw = json[key];
      if (raw is! Map) return const {};
      return {
        for (final entry in raw.entries)
          if (entry.value is Map)
            '${entry.key}': ActressRemoteShardRef.fromJson(
              Map<String, dynamic>.from(entry.value as Map),
            ),
      };
    }

    final categories = <({String name, int count})>[];
    final rawCategories = json['categories'];
    if (rawCategories is List) {
      for (final raw in rawCategories) {
        if (raw is Map) {
          categories.add((
            name: '${raw['name'] ?? ''}',
            count: (raw['count'] as num?)?.toInt() ?? 0,
          ));
        }
      }
    }
    final rosterRaw = json['roster'];
    return ActressRemoteManifest(
      version: '${json['version'] ?? ''}',
      works: (counts['works'] as num?)?.toInt() ?? 0,
      actresses: (counts['actresses'] as num?)?.toInt() ?? 0,
      playUrls: (counts['playUrls'] as num?)?.toInt() ?? 0,
      categories: categories,
      roster: rosterRaw is Map
          ? ActressRemoteShardRef.fromJson(Map<String, dynamic>.from(rosterRaw))
          : null,
      workShards: shardsOf('workShards'),
      actressShards: shardsOf('actressShards'),
      actressLarge: () {
        final raw = json['actressLarge'];
        if (raw is! Map) {
          return const <
            String,
            ({int count, List<ActressRemoteShardRef> shards})
          >{};
        }
        return {
          for (final entry in raw.entries)
            if (entry.value is Map)
              '${entry.key}': (
                count: ((entry.value as Map)['count'] as num?)?.toInt() ?? 0,
                shards: [
                  for (final shard
                      in ((entry.value as Map)['shards'] as List? ?? const []))
                    if (shard is Map)
                      ActressRemoteShardRef.fromJson(
                        Map<String, dynamic>.from(shard),
                      ),
                ],
              ),
        };
      }(),
    );
  }
}

/// 远程读客户端：清单与分片单飞拉取 + 磁盘缓存 + 内存缓存。
/// 任何一路失败抛中文 [FormatException]，调用方回落本地/
/// 加载路，不拿空结果冒充查无此片。
class ActressDbRemoteClient {
  ActressDbRemoteClient({
    ActressRemoteFetcher? fetcher,
    Future<Directory> Function()? cacheDirectoryProvider,
    List<Uri>? baseCandidates,
    Future<List<int>?> Function(String relative)? authFetcher,
  }) : _fetcher = fetcher ?? _httpFetch,
       _cacheDirectoryProvider =
           cacheDirectoryProvider ?? getApplicationSupportDirectory,
       _baseCandidates = baseCandidates ?? defaultBaseCandidates,
       _authFetcher = authFetcher ??
           (fetcher == null
               ? (relative) =>
                     TgGroupAuth.instance.dbFileBytes('$remoteDir/$relative')
               : null);

  static final ActressDbRemoteClient instance = ActressDbRemoteClient();

  /// 作品分片桶数（与生成脚本一致，改桶数须同改脚本并重发分片）。
  static const workBuckets = 128;

  /// 女优作品分片桶数（同上）。
  static const actressBuckets = 64;

  static const remoteDir = 'actress-remote';

  static List<Uri> get defaultBaseCandidates {
    final raw = Uri.parse(
      'https://raw.githubusercontent.com/hoyittvggfh45/'
      'fanren-apk-plugins/main/$remoteDir/',
    );
    return [
      raw,
      for (final proxy in kPluginMarketProxies) Uri.parse('$proxy$raw'),
      Uri.parse(
        'https://cdn.jsdelivr.net/gh/hoyittvggfh45/'
        'fanren-apk-plugins@main/$remoteDir/',
      ),
    ];
  }

  final ActressRemoteFetcher _fetcher;
  final Future<Directory> Function() _cacheDirectoryProvider;
  final List<Uri> _baseCandidates;

  /// 鉴权下发路（2026-12-23 用户令库只能走 app）：先带绑定
  /// 凭证向服务端要分片，服务端验三关才给；拿不到（未绑定/
  /// 服务端未配/私有仓未就绪）过渡期回落公开候选，公开仓
  /// 分片撤下后此路是唯一路。测试注入 fetcher 时默认关。

  final Future<List<int>?> Function(String relative)? _authFetcher;

  ActressRemoteManifest? _manifest;
  bool _manifestStale = false;

  /// 清单是否来自磁盘缓存（断网兜底，版号可能旧一版）。
  bool get manifestIsStale => _manifestStale;
  Uri? _manifestBase;
  Future<ActressRemoteManifest>? _manifestFlight;
  final Map<String, Future<Object?>> _shardFlights = {};
  final Map<String, Object?> _shardMemory = {};

  /// FNV-1a 32 位分桶（与生成脚本逐字同算法，番号/女优定位
  /// 分片只靠它，两边不一致就查不到——单测钉死向量）。
  static int bucketOf(String key, int buckets) {
    var hash = 0x811c9dc5;
    for (final byte in utf8.encode(key)) {
      hash ^= byte;
      hash = (hash * 0x01000193) & 0xffffffff;
    }
    return hash % buckets;
  }

  static Future<List<int>> _httpFetch(Uri uri) async {
    final response = await http.get(uri).timeout(const Duration(seconds: 30));
    if (response.statusCode != 200) {
      throw FormatException('远程数据库读取失败（HTTP ${response.statusCode}）');
    }
    return response.bodyBytes;
  }

  /// 依次试候选基址拉同一相对文件；全失败抛最后一路中文因。
  Future<(Uri, List<int>)> _fetchFromBases(String relative, {bool race = false}) async {
    final authFetcher = _authFetcher;
    if (authFetcher != null) {
      try {
        final bytes = await authFetcher(relative);
        if (bytes != null && bytes.isNotEmpty) {
          return (Uri.parse('auth://db-file/$relative'), bytes);
        }
      } catch (_) {
        // 鉴权路拿不到回落公开候选（过渡期）。
      }
    }
    Object? lastError;
    if (race && _baseCandidates.length > 1) {
      // 清单小文件多路并行竞速（2027-01-02 远程秒开令）：
      // 串行试候选每路最长30秒，首屏等不起；先到先用，
      // 全失败才抛。分片大文件不竞速免重复流量。
      final completer = Completer<(Uri, List<int>)>();
      var pending = _baseCandidates.length;
      for (final base in _baseCandidates) {
        unawaited(() async {
          try {
            final bytes = await _fetcher(base.resolve(relative));
            if (!completer.isCompleted) completer.complete((base, bytes));
          } catch (e) {
            lastError = e;
            if (--pending == 0 && !completer.isCompleted) {
              completer.completeError(
                FormatException(
                  lastError is FormatException
                      ? (lastError as FormatException).message
                      : '远程数据库暂时读不到，检查网络后重试',
                ),
              );
            }
          }
        }());
      }
      return completer.future;
    }
    final preferred = _manifestBase;
    final bases = <Uri>[
      if (preferred != null) preferred,
      for (final base in _baseCandidates)
        if (base != preferred) base,
    ];
    for (final base in bases) {
      try {
        return (base, await _fetcher(base.resolve(relative)));
      } catch (e) {
        lastError = e;
      }
    }
    throw FormatException(
      lastError is FormatException ? lastError.message : '远程数据库暂时读不到，检查网络后重试',
    );
  }

  Future<ActressRemoteManifest> manifest({bool refresh = false}) {
    final cached = _manifest;
    if (!refresh && cached != null) return Future.value(cached);
    final flight = _manifestFlight;
    if (flight != null) return flight;
    final future = () async {
      late final Uri base;
      late final List<int> bytes;
      var stale = false;
      try {
        (base, bytes) = await _fetchFromBases('manifest.json', race: true);
        unawaited(_saveManifestCache(bytes));
      } catch (e) {
        // 断网兜底（远程秒开令）：清单落盘缓存+分片磁盘
        // 缓存，离线也能出名单；版号可能旧一版，联网后
        // 下次刷新自动追新。没缓存才真失败。
        final cachedBytes = await _loadManifestCache();
        if (cachedBytes == null) rethrow;
        base = Uri.parse('cache://actress-remote/manifest.json');
        bytes = cachedBytes;
        stale = true;
      }
      _manifestStale = stale;
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map) {
        throw const FormatException('远程数据库清单损坏');
      }
      final manifest = ActressRemoteManifest.fromJson(
        Map<String, dynamic>.from(decoded),
      );
      if (manifest.version.isEmpty) {
        throw const FormatException('远程数据库清单缺版号');
      }
      final previous = _manifest;
      _manifest = manifest;
      _manifestBase = base;
      if (previous != null && previous.version != manifest.version) {
        _shardMemory.clear();
        unawaited(_pruneOldVersionCaches(manifest.version));
      }
      return manifest;
    }();
    _manifestFlight = future;
    return future.whenComplete(() {
      if (identical(_manifestFlight, future)) _manifestFlight = null;
    });
  }

  Future<File> _manifestCacheFile() async {
    final support = await _cacheDirectoryProvider();
    final dir = Directory('${support.path}/actress_remote');
    await dir.create(recursive: true);
    return File('${dir.path}/manifest-cache.json');
  }

  Future<void> _saveManifestCache(List<int> bytes) async {
    try {
      await (await _manifestCacheFile()).writeAsBytes(bytes, flush: true);
    } catch (_) {}
  }

  Future<List<int>?> _loadManifestCache() async {
    try {
      final file = await _manifestCacheFile();
      if (!await file.exists()) return null;
      final bytes = await file.readAsBytes();
      return bytes.isEmpty ? null : bytes;
    } catch (_) {
      return null;
    }
  }

  /// 首屏预热：清单+名单分片提前拉进缓存，进演员库直接
  /// 出名单不走进度（失败静默，正式查询时再报）。
  Future<void> warmUp() async {
    try {
      await roster();
    } catch (_) {}
  }

  Future<Directory> _cacheDir(String version) async {
    final support = await _cacheDirectoryProvider();
    final dir = Directory('${support.path}/actress_remote/$version');
    await dir.create(recursive: true);
    return dir;
  }

  Future<void> _pruneOldVersionCaches(String keepVersion) async {
    try {
      final support = await _cacheDirectoryProvider();
      final root = Directory('${support.path}/actress_remote');
      if (!await root.exists()) return;
      final dirs = <Directory>[];
      await for (final entry in root.list()) {
        if (entry is Directory) dirs.add(entry);
      }
      // 保留当前版+上一版分片缓存：换版后断网仍能离线读，
      // 不一换版就把旧缓存删光。
      dirs.sort((a, b) {
        DateTime mtime(Directory d) {
          try {
            return d.statSync().modified;
          } catch (_) {
            return DateTime(0);
          }
        }
        return mtime(b).compareTo(mtime(a));
      });
      var kept = 0;
      for (final dir in dirs) {
        if (dir.path.endsWith('/$keepVersion') || kept < 1) {
          if (!dir.path.endsWith('/$keepVersion')) kept++;
          continue;
        }
        await dir.delete(recursive: true);
      }
    } catch (_) {}
  }

  /// 拉一分片并解码 JSON：内存→磁盘缓存（验 sha）→网络
  /// （验 sha 后落盘）。同分片并发只拉一次。
  Future<Object?> _shard(ActressRemoteShardRef ref) {
    final memory = _shardMemory[ref.file];
    if (memory != null) return Future.value(memory);
    final flight = _shardFlights[ref.file];
    if (flight != null) return flight;
    final future = () async {
      final manifest = await this.manifest();
      List<int>? bytes;
      File? cacheFile;
      try {
        final dir = await _cacheDir(manifest.version);
        cacheFile = File('${dir.path}/${ref.file.replaceAll('/', '_')}');
        if (await cacheFile.exists()) {
          final cached = await cacheFile.readAsBytes();
          if (_shaMatches(cached, ref)) bytes = cached;
        }
      } catch (_) {}
      if (bytes == null) {
        final (_, fetched) = await _fetchFromBases(ref.file);
        if (!_shaMatches(fetched, ref)) {
          throw const FormatException('远程数据库分片校验没通过，请重试');
        }
        bytes = fetched;
        try {
          await cacheFile?.writeAsBytes(fetched, flush: true);
        } catch (_) {}
      }
      final decoded = jsonDecode(utf8.decode(gzip.decode(bytes)));
      _shardMemory[ref.file] = decoded;
      return decoded;
    }();
    _shardFlights[ref.file] = future;
    return future.whenComplete(() {
      if (identical(_shardFlights[ref.file], future)) {
        _shardFlights.remove(ref.file);
      }
    });
  }

  bool _shaMatches(List<int> bytes, ActressRemoteShardRef ref) =>
      ref.sha256.isEmpty || sha256.convert(bytes).toString() == ref.sha256;

  /// 女优名单全表（一个分片）：行形 [cate_id, 名, 头像, 作品数]。
  Future<List<List<Object?>>> roster() async {
    final manifest = await this.manifest();
    final ref = manifest.roster;
    if (ref == null) throw const FormatException('远程数据库缺女优名单分片');
    final decoded = await _shard(ref);
    if (decoded is! List) throw const FormatException('远程女优名单损坏');
    return [
      for (final row in decoded)
        if (row is List) row.cast<Object?>(),
    ];
  }

  /// 名单搜索/分页：拉名单分片后本地过滤（名单一个分片，
  /// 之后全走缓存，搜索即时）。
  Future<({int total, List<Map<String, dynamic>> items})> searchActresses(
    String query, {
    int page = 1,
    int limit = 24,
  }) async {
    final rows = await roster();
    final needle = query.trim().toLowerCase();
    final matched =
        [
          for (final row in rows)
            if (needle.isEmpty ||
                '${row.length > 1 ? row[1] : ''}'.toLowerCase().contains(
                  needle,
                ))
              row,
        ]..sort((a, b) {
          final countA = a.length > 3 ? (a[3] as num?)?.toInt() ?? 0 : 0;
          final countB = b.length > 3 ? (b[3] as num?)?.toInt() ?? 0 : 0;
          return countB.compareTo(countA);
        });
    final start = (page - 1) * limit;
    final slice = start >= matched.length
        ? const <List<Object?>>[]
        : matched.sublist(
            start,
            start + limit > matched.length ? matched.length : start + limit,
          );
    return (
      total: matched.length,
      items: [
        for (final row in slice)
          {
            'cateId': '${row.isNotEmpty ? row[0] : ''}',
            'name': '${row.length > 1 ? row[1] : ''}',
            'avatar': '${row.length > 2 ? row[2] : ''}',
            'count': row.length > 3 ? (row[3] as num?)?.toInt() ?? 0 : 0,
            'workCount': row.length > 3 ? (row[3] as num?)?.toInt() ?? 0 : 0,
          },
      ],
    );
  }

  Map<String, dynamic> _workItem(List<Object?> row, {bool full = false}) {
    String at(int index) => row.length > index ? '${row[index] ?? ''}' : '';
    List<String> pipeAt(int index) => at(index)
        .split('|')
        .map((part) => part.trim())
        .where((part) => part.isNotEmpty)
        .toList();
    // 与本地库 detail 同形状（2026-12-17 用户报本地数据库
    // 不能播放定根）：playUrls 必须是地址字符串列表。此前回
    // {url, from} 映射列表，详情页按字符串收线时把整串
    // "{url: https://...}" 拿去判直链全被过滤，本地线路
    // 一条都进不了竞速，页面只剩暂无可播线路。磁力行另拆
    // magnetUrls，与本地 detail 同口径。
    final playUrls = <String>[];
    final magnetUrls = <String>[];
    if (full && row.length > 7 && row[7] is List) {
      for (final raw in row[7] as List) {
        if (raw is List && raw.isNotEmpty) {
          final url = '${raw[0] ?? ''}'.trim();
          final from = raw.length > 1 ? '${raw[1] ?? ''}' : '';
          if (url.isEmpty) continue;
          if (!playUrls.contains(url)) playUrls.add(url);
          if ((from.trim().toLowerCase() == 'magnet' ||
                  url.toLowerCase().startsWith('magnet:')) &&
              !magnetUrls.contains(url)) {
            magnetUrls.add(url);
          }
        }
      }
    }
    final directUrls = [
      for (final url in playUrls)
        if (!magnetUrls.contains(url)) url,
    ];
    return {
      'vodId': at(0),
      'title': at(1),
      'pic': at(2),
      'category': at(3),
      'typeName': at(3),
      'code': at(0),
      'date': '',
      'actress': full ? at(6) : '',
      'play': directUrls.isNotEmpty
          ? directUrls.first
          : (playUrls.isEmpty ? '' : playUrls.first),
      if (full) 'tags': pipeAt(4),
      if (full) 'stills': pipeAt(5),
      if (full) 'playUrls': playUrls,
      if (full) 'magnetUrls': magnetUrls,
      if (full)
        'actresses': [
          for (final name in at(6).split('|'))
            if (name.trim().isNotEmpty) name.trim(),
        ],
    };
  }

  /// 按 vod_id 精确读作品全行（含播放线）：只拉所在一桶。
  Future<Map<String, dynamic>?> workById(String vodId) async {
    final id = vodId.trim().toLowerCase();
    if (id.isEmpty) return null;
    final manifest = await this.manifest();
    final ref = manifest.workShards['${bucketOf(id, workBuckets)}'];
    if (ref == null) return null;
    final decoded = await _shard(ref);
    if (decoded is! List) throw const FormatException('远程作品分片损坏');
    for (final row in decoded) {
      if (row is List && row.isNotEmpty && '${row[0]}' == id) {
        return _workItem(row.cast<Object?>(), full: true);
      }
    }
    return null;
  }

  /// 番号搜索：番号规范形即 vod_id 时精确命中一桶；查不到
  /// 回空（标题关键词搜索远程路不做，走本地/在线站，不假装
  /// 全库搜过）。
  Future<List<Map<String, dynamic>>> searchWorksByCode(String query) async {
    final raw = query.trim().toLowerCase();
    if (raw.isEmpty) return const [];
    final candidates = <String>{
      raw,
      raw.replaceAll(' ', '-'),
      raw.replaceAll('_', '-'),
    };
    final items = <Map<String, dynamic>>[];
    for (final candidate in candidates) {
      final item = await workById(candidate);
      // 有播放链接才显示（2026-12-20 用户令）：远程搜索回的
      // 是全行、带 playUrls，没有非空链接的作品先不显示，
      // 链接合并进在线库后自动出现。女优作品简行分片不带
      // 播放链接、远程路无从过滤，本地库路已过滤（见
      // ActressLibraryDbFallback._hasPlayLinkSql）。
      final playUrls = item?['playUrls'];
      final hasPlayLink =
          playUrls is List &&
          playUrls.any((url) => url.toString().trim().isNotEmpty);
      if (item != null && hasPlayLink) items.add(item);
    }
    return items;
  }

  /// 女优作品简行分页：只拉该女优所在一桶。
  Future<({int total, List<Map<String, dynamic>> items})> actressWorks(
    String cateId, {
    int page = 1,
    int limit = 24,
  }) async {
    final manifest = await this.manifest();
    final large = manifest.actressLarge[cateId];
    if (large != null) {
      // 大女优子分片每片 2000 部，只拉当前页所在片（跨片页
      // 拉相邻两片拼）。
      final start = (page - 1) * limit;
      if (start >= large.count) return (total: large.count, items: const <Map<String, dynamic>>[]);
      final rows = <List<Object?>>[];
      var shardIndex = start ~/ 2000;
      while (rows.length < limit && shardIndex < large.shards.length) {
        final decoded = await _shard(large.shards[shardIndex]);
        if (decoded is! List) {
          throw const FormatException('远程女优作品分片损坏');
        }
        final shardRows = [
          for (final row in decoded)
            if (row is List) row.cast<Object?>(),
        ];
        final offset = rows.isEmpty ? start % 2000 : 0;
        rows.addAll(shardRows.skip(offset).take(limit - rows.length));
        shardIndex++;
      }
      return (
        total: large.count,
        items: [for (final row in rows) _workItem(row)],
      );
    }
    final ref = manifest.actressShards['${bucketOf(cateId, actressBuckets)}'];
    if (ref == null) return (total: 0, items: const <Map<String, dynamic>>[]);
    final decoded = await _shard(ref);
    if (decoded is! Map) throw const FormatException('远程女优作品分片损坏');
    final raw = decoded[cateId];
    if (raw is! List) return (total: 0, items: const <Map<String, dynamic>>[]);
    final rows = [
      for (final row in raw)
        if (row is List) row.cast<Object?>(),
    ];
    final start = (page - 1) * limit;
    final slice = start >= rows.length
        ? const <List<Object?>>[]
        : rows.sublist(
            start,
            start + limit > rows.length ? rows.length : start + limit,
          );
    return (
      total: rows.length,
      items: [for (final row in slice) _workItem(row)],
    );
  }

  /// 查询口分发：与本地 ActressLibraryDbFallback.handle 同
  /// 形状，本地没库/远程模式时由它转到这里。远程路不支持
  /// 的 op 明说，不回假空。
  Future<Map<String, dynamic>> handleOp(Map<String, dynamic> params) async {
    final op = (params['op'] ?? '').toString();
    final page = int.tryParse('${params['page'] ?? 1}') ?? 1;
    final limitRaw = int.tryParse('${params['limit'] ?? 24}') ?? 24;
    final limit = limitRaw < 1 ? 1 : (limitRaw > 50 ? 50 : limitRaw);
    try {
      switch (op) {
        case 'actresses':
          final result = await searchActresses(
            '${params['q'] ?? ''}',
            page: page < 1 ? 1 : page,
            limit: limit,
          );
          return {
            'ok': true,
            'total': result.total,
            'actresses': result.items,
            'items': result.items,
          };
        case 'search':
        case 'globalSearch':
          final items = await searchWorksByCode('${params['q'] ?? ''}');
          return {'ok': true, 'items': items};
        case 'detail':
          final item = await workById(
            '${params['vodId'] ?? params['id'] ?? ''}',
          );
          if (item == null) return {'ok': false, 'error': '远程数据库里没这部作品'};
          return {'ok': true, 'item': item};
        case 'works':
          // 与本地口径一致：actress 传女优名或 cate_id 都收，
          // 同名多 cate_id 行一起命中合并去重。
          final actress =
              '${params['actress'] ?? params['cateId'] ?? params['actressId'] ?? ''}'
                  .trim();
          if (actress.isEmpty) {
            return {'ok': false, 'error': 'works 需要 actress 参数'};
          }
          final cateIds = <String>{};
          for (final row in await roster()) {
            if (row.length > 1 &&
                ('${row[0]}' == actress || '${row[1]}' == actress)) {
              cateIds.add('${row[0]}');
            }
          }
          if (cateIds.isEmpty) cateIds.add(actress);
          if (cateIds.length == 1) {
            final result = await actressWorks(
              cateIds.single,
              page: page < 1 ? 1 : page,
              limit: limit,
            );
            return {'ok': true, 'total': result.total, 'items': result.items};
          }
          final seen = <String>{};
          final merged = <Map<String, dynamic>>[];
          for (final cateId in cateIds) {
            final result = await actressWorks(cateId, page: 1, limit: 100000);
            for (final item in result.items) {
              if (seen.add('${item['vodId']}')) merged.add(item);
            }
          }
          final start = (page < 1 ? 0 : page - 1) * limit;
          final slice = start >= merged.length
              ? const <Map<String, dynamic>>[]
              : merged.sublist(
                  start,
                  start + limit > merged.length ? merged.length : start + limit,
                );
          return {'ok': true, 'total': merged.length, 'items': slice};
        case 'categoryFacets':
          final manifest = await this.manifest();
          return {
            'ok': true,
            'categories': [
              for (final category in manifest.categories)
                {'name': category.name, 'count': category.count},
            ],
          };
        default:
          return {'ok': false, 'error': '远程读取不支持这个查询，加载到本地后可用'};
      }
    } on FormatException catch (e) {
      return {'ok': false, 'error': e.message};
    } catch (_) {
      return {'ok': false, 'error': '远程数据库暂时读不到，检查网络后重试'};
    }
  }
}
