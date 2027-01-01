import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../services/drama_playback.dart';
import '../services/drama_site_content.dart';
import '../services/drama_sites.dart';
import '../services/js_bridge.dart';
import 'haikuo_program.dart';
import 'haikuo_site_client.dart' show HaikuoEvalFn, HaikuoVarsStore;
import 'hghubx_js_prelude.dart';

/// HGhubX 壳内一体化（海阔三期）：HGhubX 格式规则 → 壳站点
/// 数据接口，与经典海阔规则同一条路（[DramaSiteContentClient]）：
/// 规则 code 经宿主垫片（hghubx_js_prelude.dart）在 QuickJS 桥
/// 上直跑，`module.exports` 的方法集映射到壳五面——
/// tags→分类、home/category→目录、search→搜索、detail→详情、
/// playback→播放（主线＋HEVC 变体），播放走壳播放器。
///
/// 壳里没有面的能力（posts 吃瓜帖、comments 评论、account
/// 账号、authors 作者聚合、lines 线路管理）不映射：账号面还
/// 依赖壳内未实现的加密通道（ECDH＋AES-GCM），调用点如实给
/// 中文说明，不整条规则判死（放宽口径延续二期）。

/// 规则没实现某个方法：调用面据此降级（搜索回空、分类回
/// 「全部」），不算执行失败。
class HghubxNoMethodException implements Exception {
  HghubxNoMethodException(this.op);

  final String op;

  @override
  String toString() => 'HGhubX 规则没有实现 $op 方法';
}

/// 这一面要走账号加密通道、壳内未提供：给用户中文说明用。
class HghubxUnsupportedException implements Exception {
  HghubxUnsupportedException(this.op);

  final String op;

  @override
  String toString() => '这一面要走账号加密通道，壳内暂未提供';
}

/// HGhubX manifest（rawJson 顶层 `manifest` 字段）。
class HghubxManifest {
  const HghubxManifest({
    required this.id,
    required this.name,
    required this.version,
    required this.apiVersion,
    required this.capabilities,
    required this.imageDecrypt,
    required this.raw,
    this.base = '',
    this.channels = const [],
    this.firstChannel = '',
  });

  final String id;
  final String name;
  final String version;
  final String apiVersion;

  /// capabilities 原始 Map（home/search/catalog/detail/playback
  /// 等键，值是 bool 或子 Map），按原样保留不砍。
  final Map<String, dynamic> capabilities;

  /// media.imageDecrypt 原始 Map（algorithm/key/iv）；壳图片
  /// 通道暂无解密扩展点，解析保留、暂不消费（见报告缺口）。
  final Map<String, dynamic> imageDecrypt;

  final Map<String, dynamic> raw;

  /// hgsrc 源记录的站址（manifest.base）：host.info.baseUrl 与
  /// origins 由它拼，源靠它拼请求地址。{manifest, code} 形态
  /// 没有这个字段时为空，源自己在 code 里写死站址。
  final String base;

  /// hgsrc 源记录的分类表（manifest.channels，[{id, name}]）：
  /// 有它就直接当分类用，不用先跑 tags 方法（155 源分类全在
  /// 记录里，tags 多是标签面、不是分类面）。
  final List<({String id, String name})> channels;

  /// 首选分类 id（manifest.first）：home 没实现时目录回落到它。
  final String firstChannel;

  bool get hasHome => capabilities['home'] == true;
  bool get hasSearch => capabilities['search'] == true;
  bool get hasCatalog => capabilities['catalog'] != null;
  bool get hasDetail => capabilities['detail'] != null;
  bool get hasPlayback => capabilities['playback'] != null;

  /// 有没有任何一条能落壳五面的能力。
  bool get hasAnyFace => hasHome || hasSearch || hasCatalog || hasDetail;

  static HghubxManifest? tryParse(HaikuoProgram program) {
    final rawText = program.rawJson.trim();
    if (!rawText.startsWith('{')) return null;
    dynamic decoded;
    try {
      decoded = jsonDecode(rawText);
    } catch (_) {
      return null;
    }
    if (decoded is! Map) return null;
    final root = {for (final e in decoded.entries) '${e.key}': e.value};
    final manifestRaw = root['manifest'];
    if (manifestRaw is! Map) return null;
    final m = {for (final e in manifestRaw.entries) '${e.key}': e.value};
    Map<String, dynamic> subMap(String key) {
      final v = m[key];
      if (v is Map) return {for (final e in v.entries) '${e.key}': e.value};
      return const {};
    }

    final media = subMap('media');
    final channels = <({String id, String name})>[];
    final rawChannels = m['channels'];
    if (rawChannels is List) {
      for (final rawChannel in rawChannels) {
        if (rawChannel is! Map) continue;
        final channelId = '${rawChannel['id'] ?? ''}'.trim();
        final channelName = '${rawChannel['name'] ?? ''}'.trim();
        if (channelId.isEmpty || channelName.isEmpty) continue;
        channels.add((id: channelId, name: channelName));
      }
    }
    final decryptRaw = media['imageDecrypt'];
    return HghubxManifest(
      id: '${m['id'] ?? ''}',
      name: '${m['name'] ?? program.name}',
      version: '${m['version'] ?? ''}',
      apiVersion: '${m['apiVersion'] ?? ''}',
      capabilities: subMap('capabilities'),
      imageDecrypt: decryptRaw is Map
          ? {for (final e in decryptRaw.entries) '${e.key}': e.value}
          : const {},
      raw: m,
      base: '${m['base'] ?? ''}'.trim(),
      channels: channels,
      firstChannel: '${m['first'] ?? ''}'.trim(),
    );
  }
}

/// HGhubX 能力探针：回 null 表示可壳内一体化；回中文原因表示
/// 这条规则落不了壳五面（条目仍保留在插件区，不判死）。
String? hghubxShellBlockReason(HaikuoProgram program) {
  if (program.script.trim().isEmpty) return 'HGhubX 规则没有 code 内容';
  final manifest = HghubxManifest.tryParse(program);
  if (manifest == null) return 'HGhubX 规则数据不完整，读不出 manifest';
  if (!manifest.hasAnyFace) return '这条 HGhubX 规则没有影视浏览能力';
  return null;
}

// ---------------------------------------------------------------------------
// 返回结构映射（card/paged/detail/playback → 壳模型）
// ---------------------------------------------------------------------------

String _hgText(dynamic value) => value == null ? '' : '$value'.trim();

/// HGhubX card → 壳卡片。remark 优先集数（完结「全X集」、
/// 连载「更新至X集」），没有集数时用评分，都没有留空。
DramaSiteItem hghubxMapCard(Map card) {
  final total = card['total_episodes'] ?? card['episode_count'];
  final count = total is num ? total.toInt() : int.tryParse('${total ?? ''}');
  var remark = '';
  if (count != null && count > 0) {
    remark = card['is_finished'] == true ? '全$count集' : '更新至$count集';
  } else {
    final score = card['score'];
    if (score is num && score > 0) remark = '评分 $score';
  }
  var cover = _hgText(card['cover']);
  if (cover.isEmpty) {
    final fallbacks = card['cover_fallbacks'];
    if (fallbacks is List && fallbacks.isNotEmpty) {
      cover = _hgText(fallbacks.first);
    }
  }
  if (remark.isEmpty) {
    remark = _hgText(card['remarks'] ?? card['remark'] ?? card['note']);
  }
  return DramaSiteItem(
    id: _hgText(card['id']),
    title: _hgText(card['title'] ?? card['name']),
    cover: cover,
    remark: remark,
  );
}

List<DramaSiteItem> _hgItems(dynamic result) {
  if (result is! Map) return const [];
  final items = result['items'];
  if (items is! List) return const [];
  return [
    for (final raw in items)
      if (raw is Map) hghubxMapCard(raw),
  ].where((item) => item.id.isNotEmpty && item.title.isNotEmpty).toList();
}

bool _hgHasMore(dynamic result, int page, int itemCount, int size) {
  if (result is Map) {
    final pagination = result['pagination'];
    if (pagination is Map) {
      final pages = pagination['pages'];
      if (pages is num) return page < pages.toInt();
    }
  }
  return itemCount >= size;
}

// ---------------------------------------------------------------------------
// 客户端
// ---------------------------------------------------------------------------

class HghubxSiteContentClient extends DramaSiteContentClient {
  HghubxSiteContentClient({
    required this.program,
    required this.manifest,
    HaikuoEvalFn? evalFn,
    HaikuoVarsStore? varsStore,
  }) : _evalFn = evalFn ?? _defaultHghubxEval,
       _varsStore = varsStore ?? HaikuoVarsStore();

  final HaikuoProgram program;
  final HghubxManifest manifest;
  final HaikuoEvalFn _evalFn;
  final HaikuoVarsStore _varsStore;

  static const int _pageSize = 20;

  bool _initTried = false;
  List<DramaSiteCategory>? _categoriesCache;
  final Map<String, DramaSiteDetail> _detailCache = {};

  Future<dynamic> _invoke(
    String op,
    Map<String, dynamic> input, {
    int timeoutMs = 45000,
  }) async {
    if (op != 'init' && !_initTried) {
      _initTried = true;
      try {
        // init 做线路探测（结果由规则自己落存储、24 小时复用）：
        // 失败不拦正事，api 调用时规则会再选线。
        await _invoke('init', const {}, timeoutMs: 60000);
      } catch (e) {
        debugPrint('HGhubX init 未成功（${program.name}）：$e');
      }
    }
    final vars = await _varsStore.read();
    final storage = <String, String>{
      for (final e in vars.entries) e.key: '${e.value}',
    };
    final base = manifest.base.replaceAll(RegExp(r'/+$'), '');
    final assembled = buildHghubxEvalScript(
      code: program.script,
      storage: storage,
      op: op,
      input: input,
      info: {
        'baseUrl': base,
        'host': base,
        'origins': [if (base.isNotEmpty) base],
        'mediaOrigins': const <String>[],
        'publishOrigins': const <String>[],
        'name': manifest.name,
        'id': manifest.id,
        'networkMode': 'direct',
        'limits': {'timeoutMs': 25000},
      },
    );
    dynamic result;
    try {
      result = await _evalFn(assembled, timeoutMs: timeoutMs);
    } catch (e) {
      debugPrint('HGhubX 规则执行失败（${program.name}/$op）：$e');
      throw StateError('规则执行失败，请稍后重试');
    }
    if (result is! Map) throw StateError('规则没有返回数据');
    final envelope = {for (final e in result.entries) '${e.key}': e.value};
    if (envelope['__hgEnvelope'] != 1) {
      throw StateError('规则没有返回数据');
    }
    final newStorage = envelope['storage'];
    if (newStorage is Map) {
      await _varsStore.write({
        ...vars,
        for (final e in newStorage.entries) '${e.key}': '${e.value}',
      });
    }
    if (envelope['ok'] == true) return envelope['result'];
    final errorCode = '${envelope['errorCode'] ?? ''}';
    debugPrint('HGhubX 规则报错（${program.name}/$op）：${envelope['error'] ?? ''}');
    if (errorCode == 'NO_METHOD') throw HghubxNoMethodException(op);
    if (errorCode == 'UNSUPPORTED') throw HghubxUnsupportedException(op);
    throw StateError('规则执行失败，请稍后重试');
  }

  @override
  Future<List<DramaSiteCategory>> categories() async {
    final cached = _categoriesCache;
    if (cached != null) return cached;
    final categories = <DramaSiteCategory>[
      const DramaSiteCategory('all', '全部'),
    ];
    // hgsrc 记录自带分类表：直接铺平，不跑 tags（tags 是标签
    // 面、还可能要联网，分类不该被它拖住）。
    if (manifest.channels.isNotEmpty) {
      for (final channel in manifest.channels) {
        categories.add(DramaSiteCategory('cate:${channel.id}', channel.name));
      }
      _categoriesCache = categories;
      return categories;
    }
    try {
      final result = await _invoke('tags', const {});
      if (result is Map) {
        final groups = result['categories'];
        if (groups is List) {
          for (final rawGroup in groups) {
            if (rawGroup is! Map) continue;
            final code = _hgText(rawGroup['code']);
            final groupName = _hgText(rawGroup['name']);
            String? groupId;
            if (code.isNotEmpty && groupName.isNotEmpty) {
              groupId = 'cate:$code';
              categories.add(DramaSiteCategory(groupId, groupName));
            }
            final tags = rawGroup['tags'];
            if (tags is List) {
              for (final rawTag in tags) {
                if (rawTag is! Map) continue;
                final slug = _hgText(rawTag['slug']);
                final tagName = _hgText(rawTag['name']);
                if (slug.isEmpty || tagName.isEmpty) continue;
                categories.add(
                  DramaSiteCategory(
                    'tag:$slug',
                    tagName,
                    parentId: groupId ?? '',
                    path: groupName.isEmpty ? '' : '$groupName/$tagName',
                  ),
                );
              }
            }
          }
        }
      }
    } on HghubxNoMethodException {
      // 没有 tags 方法：只留「全部」，目录走 home。
    } catch (e) {
      // 分类拉不到不拦浏览：目录走 home，错误在目录面再报。
      debugPrint('HGhubX 分类获取失败（${program.name}）：$e');
    }
    _categoriesCache = categories;
    return categories;
  }

  @override
  Future<DramaSiteCatalogPage> catalog(String categoryId, int page) async {
    dynamic result;
    if (categoryId == 'all' || categoryId.isEmpty) {
      try {
        result = await _invoke('home', {'page': page, 'size': _pageSize});
      } on HghubxNoMethodException {
        try {
          result = await _invoke('category', {
            'cate': manifest.firstChannel,
            'tid': manifest.firstChannel,
            'page': page,
            'size': _pageSize,
          });
        } on HghubxNoMethodException {
          throw StateError('这条规则没有列表能力');
        }
      }
    } else {
      final cate = categoryId.contains(':')
          ? categoryId.substring(categoryId.indexOf(':') + 1)
          : categoryId;
      try {
        result = await _invoke('category', {
          'cate': cate,
          'tid': cate,
          if (categoryId.startsWith('tag:')) 'tag': cate,
          'page': page,
          'size': _pageSize,
        });
      } on HghubxNoMethodException {
        throw StateError('这条规则没有分类列表能力');
      }
    }
    final items = _hgItems(result);
    return DramaSiteCatalogPage(
      items: items,
      hasMore: _hgHasMore(result, page, items.length, _pageSize),
    );
  }

  @override
  Future<List<DramaSiteItem>> search(String query) async {
    try {
      final result = await _invoke('search', {
        'q': query,
        'keyword': query,
        'wd': query,
        'page': 1,
        'size': _pageSize,
      });
      return _hgItems(result);
    } on HghubxNoMethodException {
      // 未实现搜索按接口约定回空，搜索页不展示本站。
      return const [];
    }
  }

  @override
  Future<DramaSiteDetail> detail(String seriesId) async {
    final cached = _detailCache[seriesId];
    if (cached != null) return cached;
    final idValue = int.tryParse(seriesId) ?? seriesId;
    dynamic result;
    try {
      result = await _invoke('detail', {'id': idValue});
    } on HghubxNoMethodException {
      throw StateError('这条规则没有详情能力');
    }
    if (result is! Map) throw StateError('该规则没有返回详情数据');
    final data = {for (final e in result.entries) '${e.key}': e.value};

    final episodes = <DramaSiteEpisode>[];
    final rawEpisodes = data['episodes'];
    if (rawEpisodes is List) {
      for (final raw in rawEpisodes) {
        if (raw is! Map) continue;
        final epNum = raw['ep_num'] ?? raw['ep'] ?? raw['index'];
        final ep = epNum is num ? epNum.toInt() : int.tryParse('$epNum') ?? 0;
        if (ep <= 0) continue;
        final title = _hgText(raw['title'] ?? raw['name']);
        episodes.add(
          DramaSiteEpisode(
            videoId: '$seriesId|$ep',
            title: title.isEmpty ? '第$ep集' : title,
            seriesId: seriesId,
          ),
        );
      }
    }
    final videoUrl = _hgText(data['video_url']);
    if (episodes.isEmpty && videoUrl.isNotEmpty) {
      episodes.add(
        DramaSiteEpisode(
          videoId: '$seriesId|1',
          title: '正片',
          seriesId: seriesId,
        ),
      );
    }
    if (episodes.isEmpty) throw StateError('该规则没有返回详情数据');

    final tags = data['tags'];
    final author = data['author'];
    final authorName = author is Map ? _hgText(author['name']) : '';
    final score = data['score'];
    final detail = DramaSiteDetail(
      id: _hgText(data['id']).isEmpty ? seriesId : _hgText(data['id']),
      title: _hgText(data['title'] ?? data['name']).isEmpty
          ? program.name
          : _hgText(data['title'] ?? data['name']),
      cover: _hgText(data['cover']),
      synopsis: _hgText(data['description'] ?? data['intro']),
      extra: {
        if (tags is List && tags.isNotEmpty)
          'tags': tags.map((t) => '$t').join(' '),
        if (score is num && score > 0) 'score': '$score',
        if (authorName.isNotEmpty) 'author': authorName,
      },
      episodes: episodes,
    );
    _detailCache[seriesId] = detail;
    return detail;
  }

  @override
  Future<DramaPlaySource> playSource(DramaSiteEpisode episode) async {
    var seriesId = episode.seriesId;
    var ep = 1;
    final sep = episode.videoId.indexOf('|');
    if (sep >= 0) {
      if (seriesId.isEmpty) seriesId = episode.videoId.substring(0, sep);
      ep = int.tryParse(episode.videoId.substring(sep + 1)) ?? 1;
    }
    if (seriesId.isEmpty) seriesId = episode.videoId;
    final idValue = int.tryParse(seriesId) ?? seriesId;
    dynamic result;
    try {
      result = await _invoke('playback', {'id': idValue, 'ep': ep});
    } on HghubxNoMethodException {
      throw StateError('这条规则没有播放能力');
    }
    if (result is! Map) throw StateError('播放解析没有返回地址');
    final data = {for (final e in result.entries) '${e.key}': e.value};
    final streams = data['streams'];
    var main = _hgText(data['video_url']);
    var hevc = _hgText(data['video_url_hevc']);
    if (streams is Map) {
      if (main.isEmpty) main = _hgText(streams['main']);
      if (hevc.isEmpty) hevc = _hgText(streams['hevc']);
    }
    if (main.isEmpty && streams is Map) {
      for (final value in streams.values) {
        final candidate = _hgText(value);
        if (candidate.isNotEmpty) {
          main = candidate;
          break;
        }
      }
    }
    if (main.isEmpty) main = _hgText(data['url']);
    if (main.isEmpty) throw StateError('没有解析到播放地址');
    // playback 回的 headers（Referer/UA）必须带上：源站直链
    // 不带 Referer 基本 403 黑屏（整包服务端默认走代理中转
    // 就是这个原因），壳侧经本地媒体代理带头取流。
    final headers = <String, String>{};
    final rawHeaders = data['headers'];
    if (rawHeaders is Map) {
      for (final entry in rawHeaders.entries) {
        final value = _hgText(entry.value);
        if (value.isNotEmpty) headers['${entry.key}'] = value;
      }
    }
    return DramaPlaySource(
      url: main,
      headers: headers,
      variants: [
        if (hevc.isNotEmpty && hevc != main)
          DramaPlayVariant(name: 'HEVC', url: hevc),
      ],
    );
  }
}

Future<dynamic> _defaultHghubxEval(String script, {int timeoutMs = 30000}) =>
    JsBridge.evalRaw(script, timeoutMs: timeoutMs);
