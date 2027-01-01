// 模块角色注册表（用户 2026-12-24 09:24 截图令）：
// 「这些模块要对应啊有的是系统引擎安装了就要适配支持」
// 「我说的是不能全部都是音乐模块」「系统是系统的
// 工具是工具」。
//
// 此前 MuseTV 模块进市场全标「MuseTV模块」、所有 vpm
// 全归「音乐」分类、底栏分组除阅听外全塞多媒体组，
// 系统引擎（mpv/qjs/jar/magnet/ffmpeg/catlib/dr引擎/
// 猫源引擎）干脆不列。现按角色一一对应：
// - 系统引擎：播放/爬虫/磁力/解码/源引擎，装进引擎仓
//   供壳消费，不占内容底栏；
// - 系统运行时：nodejs/php/python/proot，供服务包引用；
// - 工具：文件/穿透/AI 网关/地图/黄历等独立工具；
// - 内容模块按对应区：听书/短剧/阅读/网盘/直播/影视；
// - 音乐只认唱KTV/MusicK（MusicBox 已删除），其余
//   vpm 不再冒充音乐模块。

/// 模块角色：市场分类 + 底栏分组 + 是否音乐。
class ModuleRole {
  const ModuleRole(this.category, this.navGroup);

  /// 市场分类（系统引擎/系统运行时/工具/听书/短剧/
  /// 阅读/网盘/直播/影视/音乐）。
  final String category;

  /// 底栏分组：media 多媒体 / reading 阅读 / 空=不占
  /// 内容底栏（系统引擎与运行时装了在市场与对应功能
  /// 里生效，不摆内容入口）。
  final String navGroup;

  bool get isMusic => category == '音乐';
  bool get isSystem => category == '系统引擎' || category == '系统运行时';
}

/// 演员库模块插件（2026-12-31 用户澄清）：该插件是给
/// Koreplay 那边用的、没说鸿蒙视界这边用。鸿蒙视界底栏/
/// 模块区/市场三面一律不露入口（已装存量也隐藏），壳内
/// 原生演员库页签保留不动。本体 id 与市场条目 id 都认。
bool isActressPluginModuleId(String id) =>
    id == 'com.fanren.actress' || id == 'com.fanren.plugin.vpm.actress';

const ModuleRole kRoleSystemEngine = ModuleRole('系统引擎', '');
const ModuleRole kRoleSystemRuntime = ModuleRole('系统运行时', '');
const ModuleRole kRoleTool = ModuleRole('工具', 'media');
const ModuleRole kRoleMusic = ModuleRole('音乐', 'media');
const ModuleRole kRoleAudio = ModuleRole('听书', 'reading');
const ModuleRole kRoleDrama = ModuleRole('短剧', 'media');
const ModuleRole kRoleReading = ModuleRole('阅读', 'reading');
const ModuleRole kRolePan = ModuleRole('网盘', 'media');
const ModuleRole kRoleLive = ModuleRole('直播', 'media');
const ModuleRole kRoleFilm = ModuleRole('影视', 'media');
const ModuleRole kRoleAdult = ModuleRole('成人', 'media');

/// 已知模块 id → 角色（MuseTV 市场 + 自家 DS/vpm）。
/// id 认市场 id、模块 id、DS 落盘 id 三种形态。
const Map<String, ModuleRole> kModuleRolesById = {
  // 音乐：只有这两件是音乐模块。
  'org.local.ktv': kRoleMusic,
  'org.jmwpower.musick': kRoleMusic,
  'musick': kRoleMusic,
  'ktv': kRoleMusic,
  // 系统引擎：内核/爬虫引擎/磁力/软解/源库/代理内核。
  'mpv': kRoleSystemEngine,
  'qjs': kRoleSystemEngine,
  'jar': kRoleSystemEngine,
  'magnet': kRoleSystemEngine,
  'ffmpeg': kRoleSystemEngine,
  'catlib': kRoleSystemEngine,
  'org.local.drengine': kRoleSystemEngine,
  'org.local.catengine': kRoleSystemEngine,
  'clash-meta': kRoleSystemEngine,
  'org.vodplus.mihomo': kRoleSystemEngine,
  'mediaproxy': kRoleSystemEngine,
  // 系统运行时。
  'nodejs': kRoleSystemRuntime,
  'php': kRoleSystemRuntime,
  'python': kRoleSystemRuntime,
  'proot': kRoleSystemRuntime,
  // 工具。
  'filebrowser': kRoleTool,
  'frp': kRoleTool,
  'chinaciv': kRoleTool,
  'huangli': kRoleTool,
  'aigw': kRoleTool,
  'zhipu-gw': kRoleTool,
  'org.lei.laodong': kRoleTool,
  'danmu-api': kRoleTool,
  'djnode': kRoleTool,
  // 听书/朗读。
  'duoju-ting': kRoleAudio,
  'duoju-ting-source': kRoleAudio,
  'ra-tts': kRoleAudio,
  // 短剧。
  'hgdj': kRoleDrama,
  'tgdrama': kRoleDrama,
  'tgdrama-source': kRoleDrama,
  'duojudrama': kRoleDrama,
  // 阅读。
  'duojuyuetting': kRoleReading,
  'legado-node': kRoleReading,
  'legado-node-source': kRoleReading,
  'legado-shelf-library': kRoleReading,
  // 网盘。
  'duojupan': kRolePan,
  'douban-pansou': kRolePan,
  'pan-driver': kRolePan,
  'OpenList': kRolePan,
  // 直播。
  'iptv-service': kRoleLive,
  'epg-tool': kRoleLive,
  'iptv-ccsh': kRoleLive,
  // 影视源包。
  'demo-sources': kRoleFilm,
  'web-rules': kRoleFilm,
  'my-home': kRoleFilm,
  // hentai-node 是成人源服务：归成人档过成人门控，
  // 不混影视（2026-12-24 审计）。
  'hentai-node': kRoleAdult,
  // 演员库插件（批1）：成人角色，底栏进多媒体组、过成人
  // 门控；市场分类另走「模块」区（条目 zone 定版）。
  'com.fanren.actress': kRoleAdult,
  'com.fanren.plugin.vpm.actress': kRoleAdult,
  // DS 二进制落盘 id（旧版二进制名推导存量）：与市场 id
  // 同角色，存量已装不串组。
  'duoju': kRoleAudio,
  'xjpan': kRolePan,
  'hg': kRoleDrama,
  'openlist': kRolePan,
  'frpc': kRoleTool,
  'clash': kRoleSystemEngine,
};

/// 按 id/名/tags 判角色：已知表优先，其余按关键词对应，
/// 判不出归工具（不冒充音乐、不塞系统）。
ModuleRole moduleRoleFor({
  required String id,
  String name = '',
  List<String> tags = const [],
}) {
  final cleanId = id.startsWith('musetv.') ? id.substring(7) : id;
  // 大小写不敏感查表：mediaProxy/OpenList 市场 id 与
  // 落盘小写 id 都要对上（审计定根 mediaproxy 误进多媒体）。
  final known =
      kModuleRolesById[cleanId] ??
      kModuleRolesById[id] ??
      kModuleRolesById[cleanId.toLowerCase()] ??
      kModuleRolesById[id.toLowerCase()];
  if (known != null) return known;
  final text = '$cleanId $name ${tags.join(' ')}'.toLowerCase();
  bool has(List<String> words) => words.any(text.contains);
  if (has(['musick', 'ktv']) || name.contains('唱K')) return kRoleMusic;
  if (has(['运行时', 'runtime', 'nodejs', 'proot'])) {
    return kRoleSystemRuntime;
  }
  if (has(['引擎', '内核', 'engine', 'mpv', 'qjs', 'ffmpeg', '磁力'])) {
    return kRoleSystemEngine;
  }
  if (has(['听书', '朗读', 'tts', 'audio'])) return kRoleAudio;
  if (has(['短剧', 'drama'])) return kRoleDrama;
  if (has(['阅读', '小说', '漫画', '书架', '阅听', 'yuetting', 'legado'])) {
    return kRoleReading;
  }
  if (has(['网盘', '盘搜', 'openlist', 'pan'])) return kRolePan;
  if (has(['直播', 'iptv', 'epg'])) return kRoleLive;
  if (has(['影视', '电影', 'film', 'vod'])) return kRoleFilm;
  return kRoleTool;
}

/// 核心模块区切换钮排序：音乐在前（唱KTV/MusicK 已知
/// 序由调用方先排），其后内容、工具，系统引擎殿后——
/// 系统是系统的，不与内容模块混排冒充。
int moduleRoleSortRank(ModuleRole role) => switch (role.category) {
  '音乐' => 0,
  '听书' || '短剧' || '阅读' || '网盘' || '直播' || '影视' || '成人' => 1,
  '工具' => 2,
  '系统引擎' => 3,
  '系统运行时' => 4,
  _ => 2,
};
