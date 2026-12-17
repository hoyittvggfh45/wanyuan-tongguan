// 内置站点热更新的落盘文件层（2026-12-16 用户令「内置站点
// 也要支持热更新来更新」）：随包站点库是 assets，热补丁
// （libapp.so）带不了资产，此前修站点只能等整包（51 站修复
// eb936aa 就卡在这里）。改走与热补丁/整包更新同仓的远程
// 通道：清单 builtin-sites/manifest.json + Release 资产
// （site_library.sql.gz + roster.json），壳自动查、下载、
// 验大小/SHA-256/站点库签名后原子落到本目录，装载链优先
// 读这里、随包资产作兜底，不用重装、不用重启、当场生效。
//
// 本文件是叶子层（只依赖 dart/crypto）：site_library、
// live_sources、builtin_site_update 三处共用路径与校验口径，
// 不互相循环引用。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// 热更新内置站点库目录名（应用支持目录下，与 site_library
/// 同级子目录：site_library/hot_builtin/）。
const builtinSiteHotDirName = 'hot_builtin';
const builtinSiteHotSqlName = 'site_library.sql.gz';
const builtinSiteHotRosterName = 'roster.json';
const builtinSiteHotMetaName = 'meta.json';

Directory builtinSiteHotDir(Directory supportDir) =>
    Directory('${supportDir.path}/site_library/$builtinSiteHotDirName');

/// 已安装的热更新内置站点库元信息。meta.json 最后落盘，是
/// 「这一对文件是一套」的凭据：sql/roster 任一与 meta 记的
/// SHA 对不上（落盘中途被杀、文件被清、备份还原残缺）整套
/// 不认，装载链回落随包资产，不拿半套新库顶掉能用的旧库。
class BuiltinSiteHotMeta {
  const BuiltinSiteHotMeta({
    required this.version,
    required this.sqlSha256,
    required this.rosterSha256,
    required this.stationCount,
    this.notes = '',
    this.maxShellVersionCode = 0,
    this.bundledSqlSha256 = '',
    this.libraryVersion = '',
  });

  /// 热更新版本号，单调递增（发布脚本默认用日期时分，如
  /// 202612161030），只认比已装大的，不倒退。
  final int version;
  final String sqlSha256;
  final String rosterSha256;
  final int stationCount;
  final String notes;

  /// 适用整包 versionCode 上限，0=不限（B9：清单条目带了
  /// 这个值，装完必须落进 meta——此前只在选版时用一次，
  /// 整包升级越过上限后已装旧热库仍被装载链无条件优先，
  /// 顶替新随包库）。
  final int maxShellVersionCode;

  /// 安装当时随包站点库 sql 的 SHA-256（B9）：整包升级换了
  /// 随包库（sha 变）即证明随包已是另一套，旧热套作废、
  /// 随包优先，等新热套发布再顶替。空=旧 meta 没记，靠
  /// [libraryVersion] 与随包名单比对兜底。
  final String bundledSqlSha256;

  /// 热套名单的 library_version（安装时从 roster 摘）：
  /// 旧 meta 没记随包 sha 时，与当前随包名单的
  /// library_version 比大小判新旧。
  final String libraryVersion;

  Map<String, Object?> toJson() => {
    'version': version,
    'sqlSha256': sqlSha256,
    'rosterSha256': rosterSha256,
    'stationCount': stationCount,
    'notes': notes,
    'maxShellVersionCode': maxShellVersionCode,
    'bundledSqlSha256': bundledSqlSha256,
    'libraryVersion': libraryVersion,
  };

  static BuiltinSiteHotMeta? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final version = raw['version'];
    final sqlSha = raw['sqlSha256'];
    final rosterSha = raw['rosterSha256'];
    final count = raw['stationCount'];
    if (version is! num ||
        sqlSha is! String ||
        rosterSha is! String ||
        count is! num) {
      return null;
    }
    if (sqlSha.length != 64 || rosterSha.length != 64) return null;
    final maxShell = raw['maxShellVersionCode'];
    final bundledSha = raw['bundledSqlSha256'];
    return BuiltinSiteHotMeta(
      version: version.toInt(),
      sqlSha256: sqlSha.toLowerCase(),
      rosterSha256: rosterSha.toLowerCase(),
      stationCount: count.toInt(),
      notes: raw['notes'] is String ? raw['notes'] as String : '',
      maxShellVersionCode: maxShell is num ? maxShell.toInt() : 0,
      bundledSqlSha256: bundledSha is String ? bundledSha.toLowerCase() : '',
      libraryVersion: raw['libraryVersion'] is String
          ? raw['libraryVersion'] as String
          : '',
    );
  }
}

/// 已装热套对当前整包还适不适用（B9 纯函数）：任一命中即
/// 作废、装载链回落随包库——
/// - 整包 versionCode 越过热套声明的适用上限；
/// - 安装时记的随包 sql sha 与当前随包 sha 不同（整包已
///   换新随包库，旧热套不许顶替）；
/// - 旧 meta 没记随包 sha 时，当前随包名单 library_version
///   不比热套旧（>=，同版也算随包已含这套）。
/// 判据缺失（当前值取不到）时不作废：取不到随包信息不许
/// 把能用的热库误杀回更旧的随包库。
bool builtinSiteHotUsable(
  BuiltinSiteHotMeta meta, {
  int shellVersionCode = 0,
  String? bundledSqlSha256,
  String? bundledLibraryVersion,
}) {
  if (meta.maxShellVersionCode > 0 &&
      shellVersionCode > meta.maxShellVersionCode) {
    return false;
  }
  if (meta.bundledSqlSha256.isNotEmpty &&
      bundledSqlSha256 != null &&
      bundledSqlSha256.isNotEmpty &&
      meta.bundledSqlSha256 != bundledSqlSha256.toLowerCase()) {
    return false;
  }
  if (meta.bundledSqlSha256.isEmpty &&
      meta.libraryVersion.isNotEmpty &&
      bundledLibraryVersion != null &&
      bundledLibraryVersion.isNotEmpty &&
      compareSiteLibraryVersions(bundledLibraryVersion, meta.libraryVersion) >=
          0) {
    return false;
  }
  return true;
}

/// 站点库 library_version 比较：纯数字段逐段比（20261127、
/// 2026.11.27 同形），比不出大小回 0（不作废热套）。
int compareSiteLibraryVersions(String a, String b) {
  List<int> parts(String value) => [
    for (final segment in value.split(RegExp(r'[^0-9]+')))
      if (segment.isNotEmpty) int.tryParse(segment) ?? 0,
  ];
  final left = parts(a);
  final right = parts(b);
  if (left.isEmpty || right.isEmpty) return 0;
  final length = left.length > right.length ? left.length : right.length;
  for (var i = 0; i < length; i++) {
    final x = i < left.length ? left[i] : 0;
    final y = i < right.length ? right[i] : 0;
    if (x != y) return x.compareTo(y);
  }
  return 0;
}

/// 名单文本里摘 library_version（摘不到回空串）。
String siteLibraryRosterVersionOf(String rosterText) {
  try {
    final decoded = jsonDecode(rosterText);
    if (decoded is Map) return '${decoded['library_version'] ?? ''}';
  } catch (_) {}
  return '';
}

/// 读已装热更新元信息（不验文件内容）：meta 缺失/坏回 null。
Future<BuiltinSiteHotMeta?> readBuiltinSiteHotMeta(Directory supportDir) async {
  try {
    final file = File(
      '${builtinSiteHotDir(supportDir).path}/$builtinSiteHotMetaName',
    );
    if (!await file.exists()) return null;
    return BuiltinSiteHotMeta.fromJson(jsonDecode(await file.readAsString()));
  } catch (_) {
    return null;
  }
}

/// 读已装热更新站点库字节并验整套：meta 在、sql/roster 两
/// 文件都在且 SHA 与 meta 一字不差才回字节；任一不符回 null
/// （调用方回落随包资产）。sql 约 11MB，装载链本来就要算
/// 资产 sha 做戳，这里顺手验完不额外费一程。
Future<({Uint8List sqlBytes, String rosterText, BuiltinSiteHotMeta meta})?>
readVerifiedBuiltinSiteHotFiles(Directory supportDir) async {
  try {
    final meta = await readBuiltinSiteHotMeta(supportDir);
    if (meta == null) return null;
    final dir = builtinSiteHotDir(supportDir);
    final sqlFile = File('${dir.path}/$builtinSiteHotSqlName');
    final rosterFile = File('${dir.path}/$builtinSiteHotRosterName');
    if (!await sqlFile.exists() || !await rosterFile.exists()) return null;
    final sqlBytes = await sqlFile.readAsBytes();
    if (sqlBytes.isEmpty) return null;
    if (sha256.convert(sqlBytes).toString() != meta.sqlSha256) return null;
    final rosterBytes = await rosterFile.readAsBytes();
    if (rosterBytes.isEmpty) return null;
    if (sha256.convert(rosterBytes).toString() != meta.rosterSha256) {
      return null;
    }
    return (
      sqlBytes: sqlBytes,
      rosterText: utf8.decode(rosterBytes),
      meta: meta,
    );
  } catch (_) {
    return null;
  }
}

/// 只读热更新名单文本（名单读点用，不整读 11MB sql）：meta
/// 在且 roster SHA 对得上才回文本，否则 null 回落随包名单。
/// sql 本体坏没坏由装载链整套校验把关，名单先行显示新站
/// 名单、点开装载失败还有随包库兜底，不会整批打不开。
Future<String?> readVerifiedBuiltinSiteHotRoster(Directory supportDir) async {
  try {
    final meta = await readBuiltinSiteHotMeta(supportDir);
    if (meta == null) return null;
    final file = File(
      '${builtinSiteHotDir(supportDir).path}/$builtinSiteHotRosterName',
    );
    if (!await file.exists()) return null;
    final bytes = await file.readAsBytes();
    if (bytes.isEmpty) return null;
    if (sha256.convert(bytes).toString() != meta.rosterSha256) return null;
    return utf8.decode(bytes);
  } catch (_) {
    return null;
  }
}

/// 原子安装一套已验过的热更新文件：先写临时文件再逐个改名
/// 就位，meta 最后落——中途被杀只会留下 meta 与文件 SHA 对
/// 不上的残套，读取侧整套不认、回落随包资产，旧热库/随包
/// 库照常能用。调用方须先验大小/SHA/站点库签名/名单对平，
/// 本函数只管落盘顺序。
Future<void> installBuiltinSiteHotFiles(
  Directory supportDir, {
  required List<int> sqlBytes,
  required List<int> rosterBytes,
  required BuiltinSiteHotMeta meta,
}) async {
  final dir = builtinSiteHotDir(supportDir);
  await dir.create(recursive: true);
  Future<void> writeAtomic(String name, List<int> bytes) async {
    final tmp = File('${dir.path}/$name.tmp');
    await tmp.writeAsBytes(bytes, flush: true);
    await tmp.rename('${dir.path}/$name');
  }

  await writeAtomic(builtinSiteHotSqlName, sqlBytes);
  await writeAtomic(builtinSiteHotRosterName, rosterBytes);
  await writeAtomic(
    builtinSiteHotMetaName,
    utf8.encode(jsonEncode(meta.toJson())),
  );
}
