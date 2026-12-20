import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'actress_mytv_bind.dart';

/// 一键爬取的模式。
enum WhosCrawlMode {
  /// 整站全量（影片库＋详情＋演员索引/演员页＋排行＋帧＋专题）。
  full,

  /// 按分类：勾哪面爬哪面（专题/帧/排行/影片库）。
  category,

  /// 按女优：只爬选中女优的演员页。
  actress,
}

/// 帧探索八维度＋全部（crawl.py WHOS_DIMS：dim id / slug / 名）。
const whosFrameDims = <({String id, String slug, String label})>[
  (id: '', slug: '', label: '全部帧'),
  (id: '1', slug: 'clothes', label: '服装'),
  (id: '2', slug: 'location', label: '地点'),
  (id: '3', slug: 'closeup', label: '特写'),
  (id: '4', slug: 'pose', label: '姿势'),
  (id: '5', slug: 'action', label: '行为'),
  (id: '6', slug: 'expression', label: '表情'),
  (id: '7', slug: 'prop', label: '道具'),
  (id: '8', slug: 'other', label: '其他'),
];

/// 专题六类（crawl.py WHOS_TOPIC_CATS）。
const whosTopicCats = <({String slug, String label})>[
  (slug: '', label: '全部'),
  (slug: 'personal-topic', label: '个人精选'),
  (slug: 'uncensored-topic', label: '无码专题'),
  (slug: 'clothes-topic', label: '服装专题'),
  (slug: 'scene-topic', label: '场景专题'),
  (slug: 'story-topic', label: '情节专题'),
];

/// 排行榜三子榜 × 四周期（crawl.py list_whos_ranking）。
const whosRankingSubs = <({String slug, String label})>[
  (slug: 'frame', label: '帧榜'),
  (slug: 'video', label: '影片榜'),
  (slug: 'actress', label: '演员榜'),
];
const whosRankingPeriods = <({String slug, String label})>[
  (slug: '24h', label: '24小时'),
  (slug: '7d', label: '近7天'),
  (slug: '30d', label: '近30天'),
  (slug: 'total', label: '总榜'),
];

/// 视频列表总页数（站方宣称 341,844 部 ÷ 12，HANDOVER 常量）。
const whosVideoTotalPages = 28487;

/// 素人特殊名（演员页排序排队尾，HANDOVER 11.3）。
const whosAmateurName = '素人';

/// 目标站缺省根（whos 类源）：设置没选站、或选的站地址
/// 拿不到时引擎回落这里。
const String whosDefaultBaseUrl = 'https://whos.tv';

/// 爬取引擎口径（用户 2026-12-04 补令）：选中的站按其
/// 登记引擎走内置蜘蛛宿主取数——Python 站走 py 蜘蛛宿主、
/// Java 站走 jar 蜘蛛宿主，经蜘蛛自身的分类/详情接口分页
/// 取数落库；不许另起裸 HTTP 抓站绕开蜘蛛层。
abstract final class WhosCrawlEngine {
  /// whos 本站：本树没有 whos 的蜘蛛登记（站点库实查无此
  /// 登记），走 whos 专用爬取引擎（既有实现，不冒充蜘蛛）。
  static const dedicated = 'dedicated';

  /// pyImport 登记：PyBridge 宿主（PySiteContentClient）。
  static const python = 'python';

  /// jarImport 登记：JarBridge 宿主（JarSiteContentClient）。
  static const java = 'java';

  /// 其余有统一客户端可调用面的登记（MacCMS/JS/XBPQ/书源/
  /// 插件/网盘等，同样经蜘蛛层 DramaSiteContentClient 取数）。
  static const spider = 'spider';

  /// 登记在本机没有可调用面（如 drpy JS 站运行时未接入）：
  /// 爬取直接中文拦下，不许裸抓冒充。
  static const unsupported = 'unsupported';

  /// 8k影库本站：专用爬取引擎（yk8_crawl.dart），与 whos
  /// 同窗口同口径，库文件独立不互相覆盖。
  static const yk8 = 'yk8';

  static String labelOf(String engine) => switch (engine) {
    dedicated => 'whos 专用引擎',
    python => 'Python 蜘蛛',
    java => 'Java 蜘蛛',
    spider => '站源蜘蛛',
    yk8 => '8k影库专用引擎',
    _ => '暂无可用引擎',
  };
}

/// 爬取目标站（窗口站点筛选框的一项）：id 与影视站点列表
/// 的站 id 对齐；baseUrl 是引擎拼路径的站根（同结构 whos
/// 类源的镜像地址），拿不到地址时为空串、引擎回落
/// [whosDefaultBaseUrl]；engine 是该站的登记引擎口径
/// （见 [WhosCrawlEngine]），爬取按它分发。
class WhosCrawlTargetSite {
  const WhosCrawlTargetSite({
    required this.id,
    required this.name,
    this.baseUrl = '',
    this.engine = WhosCrawlEngine.dedicated,
  });

  final String id;
  final String name;
  final String baseUrl;
  final String engine;

  /// 内置缺省项：whos 本站。
  static const whosDefault = WhosCrawlTargetSite(
    id: 'whos',
    name: 'whos.tv',
    baseUrl: whosDefaultBaseUrl,
  );

  /// 内置项：8k影库（动态子域名，baseUrl 只作种子，
  /// 爬取时重解析当前域名，见 yk8_crawl.dart）。
  static const yk8Default = WhosCrawlTargetSite(
    id: 'yk8yingku',
    name: '8k影库',
    baseUrl: 'https://8kyingku8218725.buzz',
    engine: WhosCrawlEngine.yk8,
  );
}

/// 爬取设置（持久化：打开窗口即上次选好的样子）。
class WhosCrawlSettings {
  WhosCrawlSettings({
    this.mode = WhosCrawlMode.full,
    this.videoStartPage = 1,
    this.videoPageLimit,
    this.fullActressPageLimit,
    bool? catVideoLibrary,
    Set<String>? catRankingSubs,
    Set<String>? catFrameDims,
    Set<String>? catTopicCats,
    this.framesStartPage = 1,
    this.framesPageLimit,
    this.topicsStartPage = 1,
    this.topicsPageLimit,
    this.actressName = '',
    this.actressPageLimit,
    this.targetSiteId = 'whos',
    this.targetSiteName = 'whos.tv',
    this.targetBaseUrl = whosDefaultBaseUrl,
    this.targetEngine = WhosCrawlEngine.dedicated,
    this.threadCount = 3,
    this.ykActresses = true,
    this.ykStudios = true,
    this.ykCategories = true,
    this.ykDetailPlay = true,
  }) : catVideoLibrary = catVideoLibrary ?? true,
       catRankingSubs =
           catRankingSubs ?? {for (final s in whosRankingSubs) s.slug},
       catFrameDims = catFrameDims ?? {for (final d in whosFrameDims) d.slug},
       catTopicCats = catTopicCats ?? {for (final c in whosTopicCats) c.slug};

  WhosCrawlMode mode;

  /// 影片库范围：起始页（1 起）＋页数上限（null = 到全量末页）。
  int videoStartPage;
  int? videoPageLimit;

  /// 整站全量时每位女优的演员页上限（null = 全部页）。
  int? fullActressPageLimit;

  // 按分类勾选。
  bool catVideoLibrary;
  Set<String> catRankingSubs;
  Set<String> catFrameDims;
  Set<String> catTopicCats;

  /// 帧/专题的页范围（每维度/每分类共用一段）。
  int framesStartPage;
  int? framesPageLimit;
  int topicsStartPage;
  int? topicsPageLimit;

  // 按女优。
  String actressName;
  int? actressPageLimit;

  // 目标站点（窗口筛选框选的站；默认 whos 本站）。
  String targetSiteId;
  String targetSiteName;
  String targetBaseUrl;

  /// 目标站的登记引擎口径（见 [WhosCrawlEngine]）：爬取按
  /// 它分发——蜘蛛站走蜘蛛宿主、whos 走专用引擎、无可用
  /// 引擎的站直接拦下。
  String targetEngine;

  /// 并发线程数（用户令「要设置线程爬取」）：任务池同时
  /// 取页的工人路数。默认 3，窗口里可改；实际生效值走
  /// [effectiveThreadCount] 钳制（1–10，防手滑填出失控
  /// 并发把站点打挂或把自己限流）。
  int threadCount;

  // 8k影库范围勾选（整站爬取分面）：女优索引+女优作品列表 /
  // 片商索引+片商作品列表 / 分类清单+分类列表打标签 /
  // 详情+播放链接。不能爬的分类入口壳里剔除、勾不到，
  // 不在设置面出现。
  bool ykActresses;
  bool ykStudios;
  bool ykCategories;
  bool ykDetailPlay;

  int get effectiveThreadCount =>
      threadCount < 1 ? 1 : (threadCount > 10 ? 10 : threadCount);

  /// 引擎用的站根：去空白与尾斜杠；空或不是 http(s) 时
  /// 回落 [whosDefaultBaseUrl]（镜像站登记没地址不许拼出
  /// 坏 URL）。
  String get normalizedTargetBaseUrl {
    var value = targetBaseUrl.trim();
    while (value.endsWith('/')) {
      value = value.substring(0, value.length - 1);
    }
    if (value.isEmpty ||
        !(value.startsWith('http://') || value.startsWith('https://'))) {
      return whosDefaultBaseUrl;
    }
    return value;
  }

  /// 影片库本次范围的末页（含）。
  int get videoEndPage {
    final limit = videoPageLimit;
    if (limit == null) return whosVideoTotalPages;
    final end = videoStartPage + limit - 1;
    return end > whosVideoTotalPages ? whosVideoTotalPages : end;
  }

  Map<String, Object?> toJson() => {
    'mode': mode.name,
    'videoStartPage': videoStartPage,
    'videoPageLimit': videoPageLimit,
    'fullActressPageLimit': fullActressPageLimit,
    'catVideoLibrary': catVideoLibrary,
    'catRankingSubs': catRankingSubs.toList(),
    'catFrameDims': catFrameDims.toList(),
    'catTopicCats': catTopicCats.toList(),
    'framesStartPage': framesStartPage,
    'framesPageLimit': framesPageLimit,
    'topicsStartPage': topicsStartPage,
    'topicsPageLimit': topicsPageLimit,
    'actressName': actressName,
    'actressPageLimit': actressPageLimit,
    'targetSiteId': targetSiteId,
    'targetSiteName': targetSiteName,
    'targetBaseUrl': targetBaseUrl,
    'targetEngine': targetEngine,
    'threadCount': threadCount,
    'ykActresses': ykActresses,
    'ykStudios': ykStudios,
    'ykCategories': ykCategories,
    'ykDetailPlay': ykDetailPlay,
  };

  static WhosCrawlSettings fromJson(Map<String, Object?> json) {
    Set<String> setOf(String key, Set<String> fallback) {
      final raw = json[key];
      if (raw is List) return {for (final e in raw) '$e'};
      return {...fallback};
    }

    int? optInt(String key) => (json[key] as num?)?.toInt();
    final modeName = '${json['mode'] ?? 'full'}';
    return WhosCrawlSettings(
      mode: WhosCrawlMode.values.firstWhere(
        (m) => m.name == modeName,
        orElse: () => WhosCrawlMode.full,
      ),
      videoStartPage: (json['videoStartPage'] as num?)?.toInt() ?? 1,
      videoPageLimit: optInt('videoPageLimit'),
      fullActressPageLimit: optInt('fullActressPageLimit'),
      catVideoLibrary: json['catVideoLibrary'] != false,
      catRankingSubs: setOf('catRankingSubs', {
        for (final s in whosRankingSubs) s.slug,
      }),
      catFrameDims: setOf('catFrameDims', {
        for (final d in whosFrameDims) d.slug,
      }),
      catTopicCats: setOf('catTopicCats', {
        for (final c in whosTopicCats) c.slug,
      }),
      framesStartPage: (json['framesStartPage'] as num?)?.toInt() ?? 1,
      framesPageLimit: optInt('framesPageLimit'),
      topicsStartPage: (json['topicsStartPage'] as num?)?.toInt() ?? 1,
      topicsPageLimit: optInt('topicsPageLimit'),
      actressName: '${json['actressName'] ?? ''}',
      actressPageLimit: optInt('actressPageLimit'),
      targetSiteId: '${json['targetSiteId'] ?? 'whos'}',
      targetSiteName: '${json['targetSiteName'] ?? 'whos.tv'}',
      targetBaseUrl: '${json['targetBaseUrl'] ?? whosDefaultBaseUrl}',
      targetEngine: '${json['targetEngine'] ?? WhosCrawlEngine.dedicated}',
      threadCount: (json['threadCount'] as num?)?.toInt() ?? 3,
      ykActresses: json['ykActresses'] != false,
      ykStudios: json['ykStudios'] != false,
      ykCategories: json['ykCategories'] != false,
      ykDetailPlay: json['ykDetailPlay'] != false,
    );
  }

  static const prefsKey = 'whos_crawl_settings_v1';

  static Future<WhosCrawlSettings> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(prefsKey);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          return WhosCrawlSettings.fromJson(decoded.cast<String, Object?>());
        }
      }
    } catch (_) {}
    return WhosCrawlSettings();
  }

  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(prefsKey, jsonEncode(toJson()));
  }
}

/// 保存路径：XP 窗口与导入数据库设置处共用同一个值（同一个
/// prefs 键，两边读同一处、改哪边都同步）。唯一的累积库文件
/// （whos女优库.db / whos女优库.sql）就落在这个文件夹里。
abstract final class WhosSavePath {
  static const prefsKey = 'whos_crawl_save_dir_v1';

  /// 累积库固定文件名（不按次/按分类另开文件，单库模型）。
  static const dbFileName = 'whos女优库.db';
  static const sqlFileName = 'whos女优库.sql';

  /// 8k影库累积库固定文件名（壳内自有库，与 whos 库、
  /// 服务端爬取库互不覆盖；保存文件夹与 whos 同一个设置）。
  static const ykDbFileName = '8k影库女优库.db';

  static Future<String?> storedDir() async {
    final prefs = await SharedPreferences.getInstance();
    final value = prefs.getString(prefsKey)?.trim() ?? '';
    return value.isEmpty ? null : value;
  }

  static Future<void> storeDir(String dir) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(prefsKey, dir);
  }

  /// 当前实际保存目录：存过的值优先；没设置过按本树女优库
  /// 外置库的惯例位置——MYTV 绑定目录（MYTV/db）能解析出来
  /// 就用它，否则用应用文档目录下的 whos 子目录。窗口里明示
  /// 的就是这个解析结果，不许偷偷换地方。
  static Future<String> resolveDir({
    Future<Directory?> Function()? mytvDbDir,
    Future<Directory> Function()? documentsDir,
  }) async {
    final stored = await storedDir();
    if (stored != null) return stored;
    try {
      final probe = mytvDbDir != null
          ? await mytvDbDir()
          : (await ActressMytvBind.instance.probeDbDirForRead()).dbDir;
      if (probe != null) return probe.path;
    } catch (_) {}
    final docs = documentsDir != null
        ? await documentsDir()
        : await getApplicationDocumentsDirectory();
    return path.join(docs.path, 'whos');
  }

  static String dbPathOf(String dir) => path.join(dir, dbFileName);
  static String ykDbPathOf(String dir) => path.join(dir, ykDbFileName);
  static String sqlPathOf(String dir) => path.join(dir, sqlFileName);

  /// 可写校验：目录建出来＋探针文件写删一遍。回 null = 可写；
  /// 否则回中文原因（调用方据此拦下启动，不许静默换地方）。
  static Future<String?> validateWritable(String dirPath) async {
    final dir = Directory(dirPath);
    try {
      await dir.create(recursive: true);
    } catch (e) {
      return '保存文件夹建不出来（$dirPath）：${e.toString().split('\n').first}';
    }
    final probe = File(path.join(dirPath, '.whos_write_probe'));
    try {
      await probe.writeAsString('ok', flush: true);
      await probe.delete();
    } catch (e) {
      return '保存文件夹写不进去（$dirPath）：${e.toString().split('\n').first}。'
          '请换一个文件夹再开始。';
    }
    return null;
  }
}
