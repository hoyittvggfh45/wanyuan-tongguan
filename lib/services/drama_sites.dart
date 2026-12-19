import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'builtin_core_mode.dart';
import 'builtin_site_modules.dart';

class DramaSiteCategory {
  final String id;
  final String name;

  /// 父分类 id：顶级分类为空。多级分类时指向上级分类的 id，
  /// 层级链按它走，不跨站混；各站层级按站原样保留，不压平。
  final String parentId;

  /// 从站根到本分类的完整路径（层级间用 / 连接）；单级分类
  /// 时为空或与名相同，展示时仍用名，不受影响。
  final String path;

  /// 分类级扩展字段：该站分类自带的属性（图标、描述等），
  /// 按站原样保留，不砍字段。
  final Map<String, String> extra;

  const DramaSiteCategory(
    this.id,
    this.name, {
    this.parentId = '',
    this.path = '',
    this.extra = const {},
  });

  /// 展示名：有父级时显示完整路径（电影/动作），否则显示名本身；
  /// 平铺分类的展示不受影响。
  String get displayName =>
      parentId.isNotEmpty && path.isNotEmpty ? path : name;
}

class DramaSite {
  final String id;
  final String name;
  final List<DramaSiteCategory> categories;

  const DramaSite(this.id, this.name, [this.categories = const [DramaSiteCategory('all', '全部')]]);
}

/// 极小兜底表：随包模块清单（`assets/builtin_sites/modules.json`）读不到
/// 或解析失败时顶上，保证短剧区不至于整块空白。正常路径下**不会**用到
/// 这张表——站点清单与分类都在清单里维护（2026-12-07 用户令：内置站点
/// 从核心摘出来，可卸载 / 可安装）。
const List<DramaSite> _fallbackDramaSites = [
  DramaSite('original', '番茄短剧', [
    DramaSiteCategory('all', '全部'),
    DramaSiteCategory('recommend', '推荐'),
    DramaSiteCategory('watch', '看剧'),
    DramaSiteCategory('manju', '漫剧'),
  ]),
];

List<DramaSite> _moduleSitesCache = const [];
int _moduleSitesRevision = -1;

/// 内置站表：由模块清单现算，卸载掉的站不出现在这里。
///
/// 每次清单变更（首装 / 卸载 / 安装 / 重载）`revision` 自增，这里按版本
/// 号重建一次缓存；站数两百多，重建成本可以忽略。
List<DramaSite> get dramaSites {
  if (!BuiltinSiteModules.isLoaded) {
    // 自愈：正常启动路径在 `main()` 里已 await 过装载；万一某个入口
    // （测试、后台 isolate、桌面壳）先读了站点表，这里补一次后台装载，
    // 装完 revision 自增、下一次读就是完整表。
    BuiltinSiteModules.ensureLoaded();
    return _fallbackDramaSites;
  }
  // 模式也进缓存键：装/卸核心包后站表立刻按新模式重建。
  final revision =
      BuiltinSiteModules.revision.value * 1000003 +
      BuiltinCoreMode.revision.value;
  if (revision != _moduleSitesRevision) {
    _moduleSitesRevision = revision;
    _moduleSitesCache = _buildModuleSites();
  }
  return _moduleSitesCache;
}

List<DramaSite> _buildModuleSites() {
  if (!BuiltinSiteModules.isLoaded) return _fallbackDramaSites;
  final out = <DramaSite>[];
  // 壳核心短剧（番茄/红果/镜像）恒排站表最前：模块表是扫盘
  // 顺序，番茄埋在几十站中间用户找不到（2026-12-19 报核心
  // 短剧不见）；随包快照里有、已装表里缺时按快照补行，入口
  // 不因模块文件缺失消失。
  final modules = <BuiltinSiteModule>[
    for (final id in BuiltinSiteModules.residentCoreSiteIds)
      ?(BuiltinSiteModules.byId(id) ?? BuiltinSiteModules.bundledById(id)),
    for (final module in BuiltinSiteModules.all)
      if (!BuiltinSiteModules.isResidentCoreSite(module.id)) module,
  ];
  for (final module in modules) {
    if (BuiltinSiteModules.isUninstalled(module.id)) continue;
    // 空壳模式（默认）：随包内置站只留番茄/红果，其余摘除
    // 不显示；市场/外部装的模块不是内置站，照常显示。
    if (BuiltinSiteModules.isInstalledBundled(module.id) &&
        !BuiltinCoreMode.allowsBundledModule(module.id)) {
      continue;
    }
    out.add(
      DramaSite(module.id, module.name, [
        for (final category in module.categories)
          DramaSiteCategory(
            category.id,
            category.name,
            path: category.path,
          ),
      ]),
    );
  }
  return out.isEmpty ? _fallbackDramaSites : out;
}

List<DramaSite> _extraDramaSites = const [];

/// 短剧站裸 id：`dramaSites` 表头 19 站（番茄/红果/HGTV/各果站）
/// 与名字里不带「短剧」/「漫剧」的纯短剧站（AI淫航、幻影AI、
/// AI不用钱：全部分类都是 AI 成人短剧/漫剧，见各站 py 的 classes）。
/// 短剧区与影视区的分区共用这一个判据，不各写一套。
const shortDramaSiteIds = <String>{
  'original',
  'hongguo',
  'hgtv',
  'hgtvmirror',
  'huangdou',
  'huangju',
  'yeguo',
  'yaguo',
  'maoguo',
  'fanguo',
  'guanguo',
  'heguo',
  'xingguo',
  'huaguo',
  'niuguo',
  'wangguo',
  'faguo',
  'wuguo',
  'huangdou_yh',
  'aiyinhang',
  'sexaix',
  'xandaskday',
  'youguo',
  'manman',
  'liguo',
  'ningguo',
};

/// 该站是不是短剧站：裸 id 在短剧集里，或显示名带「短剧」/「漫剧」。
/// 「漫剧」是短剧的一种形态（见 rank.dart isDrama 同款：短剧或漫剧
/// 都算剧；黄果漫剧 3 个分类是精选短剧/热播漫剧/擦边风月，全是剧）。
/// 名字判据兜底新站：以后新加的短剧站只要名字带「短剧」/「漫剧」
/// 就自动归短剧区，不用再改这张表。
/// 只含一个短剧分类的混合影视站不算：91三级（多为三级片电影）、
/// 古装AI/丁香色库类（多为视频库、仅一个 AI短剧分类）、探花短视频
/// （短视频无分集）仍归影视区，见 drama_zone_routing_test 的反例。
bool isShortDramaSite(String id, String name) =>
    shortDramaSiteIds.contains(id) ||
    BuiltinSiteModules.byId(id)?.isShortZone == true ||
    name.contains('短剧') ||
    name.contains('漫剧');

/// 短剧站表里按 id 查站名；查不到回 null（不像 dramaSiteById 那样
/// 回落首站——回落的名字会把未知影视站误判成短剧站）。
String? dramaSiteNameOrNull(String id) {
  for (final site in allDramaSites) {
    if (site.id == id) return site.name;
  }
  return null;
}

/// 外站视频卡片的 kind：短剧站 'video'（卡片下标「短剧」），影视站
/// 'film'（卡片下标「影视」）。判据与 isShortDramaSite 共用同一份
/// （id 集 + 名字含「短剧」/「漫剧」）；名字传空时只按 id 集判。
String videoCardKindForSite(String id, String name) =>
    isShortDramaSite(id, name) ? 'video' : 'film';

List<DramaSite> get allDramaSites => [...dramaSites, ..._extraDramaSites];

void registerExtraDramaSites(List<DramaSite> sites) {
  _extraDramaSites = List.unmodifiable(sites);
}

DramaSite dramaSiteById(String id) {
  final sites = allDramaSites;
  for (final site in sites) {
    if (site.id == id) return site;
  }
  return sites.isNotEmpty ? sites.first : _fallbackDramaSites.first;
}

class DramaSitePreferences {
  const DramaSitePreferences._();

  static const key = 'drama_site_id';

  static String selectedId = dramaSites.isEmpty
      ? 'original'
      : dramaSites.first.id;

  static DramaSite get selected => dramaSiteById(selectedId);

  static Future<void> load() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      final saved = preferences.getString(key);
      if (saved != null && saved.isNotEmpty) {
        selectedId = dramaSiteById(saved).id;
      }
    } catch (_) {}
  }

  static Future<void> save(String id) async {
    selectedId = dramaSiteById(id).id;
    try {
      final preferences = await SharedPreferences.getInstance();
      await preferences.setString(key, selectedId);
    } catch (_) {}
  }

  @visibleForTesting
  static void reset() {
    selectedId = dramaSites.isEmpty ? 'original' : dramaSites.first.id;
  }
}
