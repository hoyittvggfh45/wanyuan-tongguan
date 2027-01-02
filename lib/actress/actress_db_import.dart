import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'package:path/path.dart' as path;
import 'package:sqflite/sqflite.dart';

import '../services/gzip_sniff.dart';
import '../services/import_failure_record.dart';
import '../services/public_folder.dart';
import '../services/stream_copy.dart';
import 'actress_database.dart' show applyActressDbReadPragmas;
import 'actress_db_kind.dart' show startsWithSqliteMagic;
import 'actress_db_source.dart';
import 'actress_generic_db.dart';
import 'actress_incremental_import.dart';
import 'actress_library_version.dart';
import 'actress_magnet_library.dart';
import 'actress_sql_import.dart';
import 'video_db_normalize.dart';

/// 双库导入服务（2026-11-27 双库批）：统一入口收 .db / .sql /
/// .sql.gz，落点一律是 imported 槽（App 私有目录固定落点，见
/// [ActressDbSource]），外置库一个字都不写，选中文件也绝不原地
/// 当库用。
///
/// - .sql / .sql.gz：复用 [ActressSqlImporter]（流式执行→归一化
///   →结构校验→备份 .bak→换库，失败原 imported 不动）。iOS
///   现有 tile 本来就是往同一落点导（iosDbPath 与 imported 槽
///   同路径），语义一致、iOS 流程未改。
/// - .db：先验后换——选中文件先以只读方式打开做结构探测
///   （[validateActressDbFile]：严格结构认 videos 表、通用结构认
///   探测到的作品表，两者都要作品数 > 0），过了才拷进 imported
///   槽：先拷到同目录中转文件，旧 imported 留 .bak，中转改名
///   就位；校验不过给中文报错、imported 槽原样不动。
///   数据库版本门已全拆（2026-11-28 用户令）：schema_meta 的
///   版本字段缺失或写任意值都不拒收，版本信息只在换库成功后
///   回读、随激活记录留痕（见 actress_library_version.dart）。
/// - 外置文件导入激活（[importExternalFile]）：外置槽的
///   MYTV/db/女优库.db 只是导入来源，点它才走上面 .db 同一条
///   链（结构校验＋拷入 imported 槽），不点不生效；外置文件
///   本身一个字不写。
///
/// 导入成功 = 激活：两路换库成功后都调
/// [ActressDbSource.markActivated] 落激活记录（origin=import），
/// 演员库才开始出数据；失败一律不落记录、已激活的旧库不动。
///
/// 报错全中文且分开说：文件读不到 / 格式不对 / 作品数为 0 /
/// 复制失败（空间不足等）各是各的文案。
///
/// 【2026-11-30 整搬批切片 2B 处置：保留为兼容门面，不删】
/// 本文件原定优先删除、消费方改接 ActressSqlImporter /
/// ActressDirectDbImporter，但实查牵连过大：import_job_service
/// （后台导入任务）、source_management_page、
/// site_library_bundle 三处生产消费 + 9 个以上测试文件都按
/// 本服务的构造注入面（dbValidator / dbVersionChecker /
/// magnetDbOpener 可注入校验与开库）装配；且
/// ActressDirectDbImporter 的校验口径（必备四表＋播放地址
/// 数 >0）严于本门面（还认通用结构作品表），全量改接会拒
/// 收现行可导的库。故按备选保留门面：.sql 路本就委托搬运
/// 后的 [ActressSqlImporter]；磁力自动登记已改委托搬运后
/// 的 [SqfliteMagnetLibraryStore.ensureAutoRegistered]；
/// .db/.db.gz 的先验后换保留门面实现（换库纪律与直导器同
/// 套：关连接→.bak→改名顶替→失败恢复），对外 API 形状
/// （ActressDbImportService / ActressDbImportOutcome /
/// validateActressDbFile）不变。

/// .db 校验结果：认得出作品表且作品数 > 0 才 [ok]。
class ActressDbValidation {
  const ActressDbValidation({
    required this.ok,
    this.works = 0,
    this.error,
  });

  final bool ok;

  /// 探测到的作品数（严格库 = videos 行数，通用库 = 作品表行数）。
  final int works;

  /// 中文失败原因（ok 时为空）。
  final String? error;
}

/// .db 校验器（可注入：测试用假件，不硬依赖真机 sqflite）。
typedef ActressDbValidator = Future<ActressDbValidation> Function(
  String dbPath,
);

/// 默认 .db 校验：只读打开选中文件探结构（见
/// [validateActressDbFile]）。
Future<ActressDbValidation> validateActressDbFile(String dbPath) async {
  final file = File(dbPath);
  if (!file.existsSync()) {
    return const ActressDbValidation(ok: false, error: '选中的文件读不到');
  }
  if (file.lengthSync() == 0) {
    return const ActressDbValidation(ok: false, error: '选中的文件是空的');
  }
  // SQLite 文件头：不是这个头就不是数据库文件，先挡掉改了
  // 后缀的文本/压缩包，报错也说得清。
  try {
    final raf = await file.open();
    final head = await raf.read(16);
    await raf.close();
    const magic = 'SQLite format 3';
    final headText = String.fromCharCodes(
      head.takeWhile((b) => b != 0),
    );
    if (!headText.startsWith(magic)) {
      return const ActressDbValidation(
        ok: false,
        error: '这个文件不是数据库文件（.db 请选择 SQLite 数据库）',
      );
    }
  } catch (_) {
    return const ActressDbValidation(ok: false, error: '选中的文件读不到');
  }
  Database? db;
  try {
    db = await openDatabase(
      dbPath,
      readOnly: true,
      singleInstance: false,
      onOpen: applyActressDbReadPragmas,
    );
    final tables = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table'",
    );
    final names = {for (final row in tables) row['name'].toString()};
    if (names.contains('videos')) {
      final rows = await db.rawQuery('SELECT COUNT(*) AS c FROM videos');
      final works = (rows.first['c'] as num?)?.toInt() ?? 0;
      if (works <= 0) {
        return const ActressDbValidation(
          ok: false,
          error: '这个数据库里没有作品，已取消导入',
        );
      }
      return ActressDbValidation(ok: true, works: works);
    }
    final schema = await probeGenericDbSchema(db);
    final worksTable = schema.worksTable;
    if (worksTable == null) {
      return const ActressDbValidation(
        ok: false,
        error: '认不出这个数据库的结构：没有同时带标题与播放地址的作品表',
      );
    }
    final escaped = worksTable.table.replaceAll('"', '""');
    final rows = await db.rawQuery('SELECT COUNT(*) AS c FROM "$escaped"');
    final works = (rows.first['c'] as num?)?.toInt() ?? 0;
    if (works <= 0) {
      return const ActressDbValidation(
        ok: false,
        error: '这个数据库里没有作品，已取消导入',
      );
    }
    return ActressDbValidation(ok: true, works: works);
  } catch (e) {
    return ActressDbValidation(
      ok: false,
      error: '这个数据库打不开：${sanitizeImportFailureReason('$e')}',
    );
  } finally {
    try {
      await db?.close();
    } catch (_) {}
  }
}

/// 一次导入的结果（.db 与 .sql 两路统一形状）。
class ActressDbImportOutcome {
  const ActressDbImportOutcome({
    required this.ok,
    this.error,
    this.videos = 0,
    this.actresses = 0,
    this.playUrls = 0,
    this.warnings = const [],
    this.needsReload = false,
  });

  final bool ok;
  final String? error;

  /// 作品数（.db 路 = 校验时数到的作品数；.sql 路 = 导入器结果）。
  final int videos;
  final int actresses;
  final int playUrls;
  final List<String> warnings;

  /// true = imported 槽文件已被换动，调用方应重读数据库。
  final bool needsReload;
}

/// .db 版本信息回读（可注入：测试用假件）。换库成功后回读
/// 新库的 schema_meta 版本字段随激活记录留痕；[error] 只报
/// 文件读不到/打不开这类结构问题，版本字段本身不再有任何
/// 拒收判定（2026-11-28 版本门全拆），调用方也不拿它拒收。
typedef ActressDbVersionChecker = Future<
  ({ActressLibraryVersionInfo info, String? error})
> Function(String dbPath);

/// 双库导入服务：文件已落到本地路径后调 [importLocalFile]。
/// 选文件（SAF 原生）与收件拷贝在管理页做，与 iOS tile 同款。
class ActressDbImportService {
  ActressDbImportService({
    ActressDbSource? source,
    ActressDbValidator? dbValidator,
    ActressSqlImporter? sqlImporter,
    ActressDbVersionChecker? dbVersionChecker,
    Future<String> Function()? publicRootProvider,
    // 导入后磁力分类自动登记开导入槽库的口（仅测试注入，
    // 生产走数据层缺省 sqflite 打开）。参数名须公开（私有初
    // 始化形参跨库传不进来），故不用 this._magnetDbOpener。
    // ignore: prefer_initializing_formals
    Future<Database> Function(String path)? magnetDbOpener,
  }) : _source = source ?? ActressDbSource.instance,
       _dbValidator = dbValidator ?? validateActressDbFile,
       _sqlImporter = sqlImporter ?? ActressSqlImporter(),
       _dbVersionChecker =
           dbVersionChecker ??
           ((path) => checkActressDbFileVersion(path)),
       _publicRootProvider = publicRootProvider ?? PublicFolder.publicRoot,
       // ignore: prefer_initializing_formals
       _magnetDbOpener = magnetDbOpener;

  final ActressDbSource _source;
  final ActressDbValidator _dbValidator;
  final ActressSqlImporter _sqlImporter;
  final ActressDbVersionChecker _dbVersionChecker;
  final Future<Database> Function(String path)? _magnetDbOpener;

  /// 手机根目录提供者（MYTV/db 直读入口用；测试可注入）。
  final Future<String> Function() _publicRootProvider;

  /// MYTV/db 目录（手机根目录下，与站点库同一个 MYTV/db）。
  ///
  /// 大文件导入的正路（2026-11-28 同病同源补修）：系统文件选择器
  /// （file_selector 安卓插件）在选文件时就把整个文件读进内存
  /// 字节数组再过通道——901MB 的女优库 .db 在点选那一步就会把
  /// 进程撑爆、闪退回桌面（站点库合并文件已真机实证）。MYTV/db
  /// 里的文件有真实稳定路径，按路径直接流式导入：不经选择器、
  /// 不拷收件文件、一字节不先进内存。
  Future<Directory> mytvDbDirectory() async {
    final root = await _publicRootProvider();
    return Directory('$root/MYTV/db');
  }

  /// MYTV/db 里能「导入」的文件：只有 .sql / .sql.gz（SQL 脚本）。
  ///
  /// 2026-12-15 用户令：.db 是现成库文件，该「挂载直读」，不该当
  /// 导入件再搬一遍数据（既慢又白耗空间）。所以这里只认 sql，db
  /// 交给 [listMytvDbMountFiles] 走挂载。
  Future<List<({String name, String path, int sizeBytes})>>
  listMytvDbImportFiles() async {
    return _listMytvDbFiles(sqlOnly: true);
  }

  /// MYTV/db 里能「挂载」的文件：只有 .db / .db.gz（现成库，直读）。
  Future<List<({String name, String path, int sizeBytes})>>
  listMytvDbMountFiles() async {
    return _listMytvDbFiles(sqlOnly: false);
  }

  /// 列 MYTV/db 下的文件：只取名字与大小，不读内容。目录不存在回空表。
  Future<List<({String name, String path, int sizeBytes})>> _listMytvDbFiles({
    required bool sqlOnly,
  }) async {
    final dir = await mytvDbDirectory();
    if (!await dir.exists()) return const [];
    final out = <({String name, String path, int sizeBytes})>[];
    await for (final entity in dir.list()) {
      if (entity is! File) continue;
      final name = entity.uri.pathSegments.last;
      final lower = name.toLowerCase();
      final isSql = lower.endsWith('.sql') || lower.endsWith('.sql.gz');
      final isDb = lower.endsWith('.db') || lower.endsWith('.db.gz');
      if (sqlOnly ? !isSql : !isDb) continue;
      out.add(
        (name: name, path: entity.path, sizeBytes: await entity.length()),
      );
    }
    out.sort((a, b) => a.name.compareTo(b.name));
    return out;
  }

  /// 导入一个本地文件（按后缀分路）到 imported 槽。
  ///
  /// [closeDatabase] 只在真正换库前调（关当前主库连接，好让读库
  /// 层重开新文件）；校验不过时不调、任何现有库都不动。
  Future<ActressDbImportOutcome> importLocalFile({
    required String localPath,
    required Future<void> Function() closeDatabase,
    void Function(ActressSqlImportProgress)? onProgress,
    bool Function()? isCancelled,
    String? sourceName,
    String origin = 'import',
  }) async {
    final outcome = await _importLocalFile(
      localPath: localPath,
      closeDatabase: closeDatabase,
      onProgress: onProgress,
      isCancelled: isCancelled,
      sourceName: sourceName,
      origin: origin,
    );
    _recordOutcome(outcome);
    return outcome;
  }

  /// 导入结果落「最近一次失败」记录（2026-11-29 失败可见化
  /// 批）：成功清掉导入范围的旧失败；失败（用户主动取消除
  /// 外）把中文原因存住，管理页进页直接展示，用户截图即可
  /// 报障、不再依赖翻日志文件。
  void _recordOutcome(ActressDbImportOutcome outcome) {
    if (outcome.ok) {
      unawaited(
        ImportFailureStore.clearIfScope(ImportFailureStore.scopeImport),
      );
      return;
    }
    final error = outcome.error;
    if (error == null || error.contains('已取消')) return;
    unawaited(
      ImportFailureStore.record(
        scopeZh: ImportFailureStore.scopeImport,
        reasonZh: error,
      ),
    );
  }

  Future<ActressDbImportOutcome> _importLocalFile({
    required String localPath,
    required Future<void> Function() closeDatabase,
    void Function(ActressSqlImportProgress)? onProgress,
    bool Function()? isCancelled,
    String? sourceName,
    String origin = 'import',
  }) async {
    final lower = localPath.toLowerCase();
    final isSql = lower.endsWith('.sql') || lower.endsWith('.sql.gz');
    final isDbGz = lower.endsWith('.db.gz');
    final isDb = lower.endsWith('.db');
    final file = File(localPath);
    if (!file.existsSync() || file.lengthSync() == 0) {
      return const ActressDbImportOutcome(
        ok: false,
        error: '选中的文件读不到或为空',
      );
    }
    final importedPath = await _source.importedDbPath();
    if (importedPath.isEmpty) {
      return const ActressDbImportOutcome(
        ok: false,
        error: '导入落点不可用，请稍后再试',
      );
    }
    // FXPK 官方包直激活（yyk-vN.sql 手动导入/在线整包
    // package.exe 直达）：认魔数不认后缀，排在后缀门槛前，
    // 在线路不用再先抽载荷文件多写一遍 438MB。包内载荷
    // 是 .db.gz，单趟流水线解压直落 staging 验 sha 激活，
    // 绝不按 .sql 逐条回放（34287882 条语句事故）。
    try {
      final raf = await file.open();
      List<int> magic;
      try {
        magic = await raf.read(4);
      } finally {
        await raf.close();
      }
      if (magic.length == 4 &&
          magic[0] == 0x46 &&
          magic[1] == 0x58 &&
          magic[2] == 0x50 &&
          magic[3] == 0x4B) {
        return _importFxpk(
          packagePath: localPath,
          importedPath: importedPath,
          closeDatabase: closeDatabase,
          sourceName: sourceName,
          onProgress: onProgress,
          isCancelled: isCancelled,
          origin: origin,
        );
      }
    } catch (_) {}
    if (!isSql && !isDb && !isDbGz) {
      return const ActressDbImportOutcome(
        ok: false,
        error: '只认 .db、.db.gz、.sql 或 .sql.gz 文件',
      );
    }
    // 分路改按内容不按后缀（2026-12-01 导入嗅探批）：后缀
    // 只作上面的收件门槛——读文件头定路（gzip 先按魔数嗅
    // 探解压看头）：解压后头是 SQLite 魔数走 .db 路（本体
    // 直走 .db、压缩的先解压），其余走 SQL 路。明文叫
    // .db.gz、二进制库叫 .sql、gzip 叫 .db 这类改名文件
    // 不再被后缀送错路整单失败。嗅探本身失败（坏 gzip
    // 等）时回落后缀分路，不让认路先于导入报错。
    var routeDb = isDb || isDbGz;
    var routeViaGz = isDbGz;
    try {
      final raf = await file.open();
      List<int> rawHead;
      try {
        rawHead = await raf.read(2);
      } finally {
        await raf.close();
      }
      final gz = hasGzipMagic(rawHead);
      final head = <int>[];
      await for (final chunk in maybeGunzipStream(file.openRead())) {
        head.addAll(chunk);
        if (head.length >= 16) break;
      }
      if (startsWithSqliteMagic(head)) {
        routeDb = true;
        routeViaGz = gz;
      } else if (head.isNotEmpty) {
        routeDb = false;
        routeViaGz = false;
      }
    } catch (_) {
      // 回落后缀分路（routeDb/routeViaGz 保持初值）。
    }
    if (!routeDb) {
      return _importSql(
        sqlPath: localPath,
        importedPath: importedPath,
        closeDatabase: closeDatabase,
        onProgress: onProgress,
        isCancelled: isCancelled,
        sourceName: sourceName,
        origin: origin,
      );
    }
    if (routeViaGz) {
      return _importDbGz(
        gzPath: localPath,
        importedPath: importedPath,
        closeDatabase: closeDatabase,
        sourceName: sourceName,
        onProgress: onProgress,
        isCancelled: isCancelled,
      );
    }
    return _importDb(
      pickedPath: localPath,
      importedPath: importedPath,
      closeDatabase: closeDatabase,
      sourceName: sourceName,
      onProgress: onProgress,
      isCancelled: isCancelled,
      origin: origin,
    );
  }

  /// FXPK 包路（2027-01-02 大库导入提速改单趟流水线）：
  /// 读头定位 data 载荷后，载荷字节流一趟走完「算 sha256
  /// → 流式解压 → 逐块落盘 staging」，验 sha 后 staging
  /// 改名换库激活。旧路三遍写盘：抽载荷文件（438MB）→
  /// 解压 staging（1.2GB）→ 再整库复制落槽（1.2GB），
  /// 且抽取走 IOSink 无背压堆内存。本机实测同口径
  /// 34.4s → 14.9s（2.3 倍），少写约 1.6GB。校验不过
  /// 原库不动、staging 删净。
  Future<ActressDbImportOutcome> _importFxpk({
    required String packagePath,
    required String importedPath,
    required Future<void> Function() closeDatabase,
    String? sourceName,
    void Function(ActressSqlImportProgress)? onProgress,
    bool Function()? isCancelled,
    String origin = 'import',
  }) async {
    final stagingPath = '$importedPath.importing-db';
    final staging = File(stagingPath);
    try {
      final packageFile = File(packagePath);
      final fileLength = await packageFile.length();
      final raf = await packageFile.open();
      try {
        if (fileLength < 10) {
          return const ActressDbImportOutcome(
            ok: false,
            error: '数据库包文件不完整，现有数据库没变',
          );
        }
        Future<List<int>> readExact(int count) async {
          final buffer = <int>[];
          while (buffer.length < count) {
            final chunk = await raf.read(count - buffer.length);
            if (chunk.isEmpty) break;
            buffer.addAll(chunk);
          }
          return buffer;
        }

        final head = await readExact(10);
        final headerLength =
            head[6] | (head[7] << 8) | (head[8] << 16) | (head[9] << 24);
        if (headerLength <= 0 || 10 + headerLength > fileLength) {
          return const ActressDbImportOutcome(
            ok: false,
            error: '数据库包文件不完整，现有数据库没变',
          );
        }
        final header = jsonDecode(utf8.decode(await readExact(headerLength)));
        Map? ref;
        if (header is Map && header['payloads'] is List) {
          for (final raw in header['payloads'] as List) {
            if (raw is Map && '${raw['type'] ?? ''}' == 'data') {
              ref = raw;
              break;
            }
          }
        }
        final offset = (ref?['offset'] as num?)?.toInt() ?? -1;
        final length = (ref?['length'] as num?)?.toInt() ?? -1;
        final expectedSha = '${ref?['sha256'] ?? ''}'.toLowerCase();
        if (ref == null ||
            offset < 0 ||
            length <= 0 ||
            offset + length > fileLength) {
          return const ActressDbImportOutcome(
            ok: false,
            error: '数据库包里没有数据库文件，现有数据库没变',
          );
        }
        await raf.setPosition(offset);
        final digestSink = _ImportDigestSink();
        final hashInput = sha256.startChunkedConversion(digestSink);
        var copied = 0;
        var lastReported = 0;
        // 载荷区间字节流：1MB 块直读，边读边算 sha、边报
        // 进度（4MB 节流，界面不被回调淹），下游解压落盘
        // 背压拉取，驻留内存恒为数块。
        Stream<List<int>> payloadStream() async* {
          var remaining = length;
          while (remaining > 0) {
            if (isCancelled?.call() ?? false) {
              throw const StreamCopyCancelled();
            }
            final chunk = await raf.read(
              remaining > 1048576 ? 1048576 : remaining,
            );
            if (chunk.isEmpty) {
              throw const FormatException('数据库包文件不完整，现有数据库没变');
            }
            hashInput.add(chunk);
            copied += chunk.length;
            remaining -= chunk.length;
            if (copied - lastReported >= 4 * 1024 * 1024 ||
                remaining == 0) {
              lastReported = copied;
              onProgress?.call(
                ActressSqlImportProgress(
                  phase: '正在解压数据库',
                  statements: copied,
                  bytesRead: copied,
                  totalBytes: length,
                ),
              );
            }
            yield chunk;
          }
        }

        await staging.parent.create(recursive: true);
        if (staging.existsSync()) await staging.delete();
        await writeStreamBackpressured(
          maybeGunzipStream(payloadStream()),
          staging,
          isCancelled: isCancelled,
          stallTimeout: const Duration(seconds: 60),
        );
        hashInput.close();
        if (copied != length) {
          return const ActressDbImportOutcome(
            ok: false,
            error: '数据库包文件不完整，现有数据库没变',
          );
        }
        if (expectedSha.isNotEmpty &&
            digestSink.digest.toString() != expectedSha) {
          return const ActressDbImportOutcome(
            ok: false,
            error: '数据库文件校验没通过，现有数据库没变',
          );
        }
      } finally {
        await raf.close();
      }
      if (!staging.existsSync() || staging.lengthSync() == 0) {
        return const ActressDbImportOutcome(
          ok: false,
          error: '解压数据库失败：解出来的文件为空，现有数据库没变',
        );
      }
      return await _importDb(
        pickedPath: stagingPath,
        importedPath: importedPath,
        closeDatabase: closeDatabase,
        sourceName: sourceName,
        onProgress: onProgress,
        isCancelled: isCancelled,
        origin: origin,
        moveStaging: true,
      );
    } on StreamCopyCancelled {
      return const ActressDbImportOutcome(ok: false, error: '导入已取消');
    } catch (e) {
      return ActressDbImportOutcome(
        ok: false,
        error: '数据库包导入失败：${sanitizeImportFailureReason('$e')}',
      );
    } finally {
      try {
        if (staging.existsSync()) await staging.delete();
      } catch (_) {}
    }
  }

  /// .db.gz 路：流式解压直落 imported 槽同目录的 staging
  /// （整文件不进内存、逐块落盘背压），再走 .db 同一条链
  /// （结构校验→改名换库→激活），staging 改名就位不再
  /// 整库复制一遍（2027-01-02 提速，省 1.2GB 写盘）。
  /// 解压失败/解出来不是数据库，都在换库之前停下、原库
  /// 不动，staging 用完即删。
  Future<ActressDbImportOutcome> _importDbGz({
    required String gzPath,
    required String importedPath,
    required Future<void> Function() closeDatabase,
    String? sourceName,
    void Function(ActressSqlImportProgress)? onProgress,
    bool Function()? isCancelled,
    String origin = 'import',
  }) async {
    final stagingPath = '$importedPath.importing-db';
    final staging = File(stagingPath);
    try {
      await staging.parent.create(recursive: true);
      if (staging.existsSync()) await staging.delete();
      final totalBytes = await File(gzPath).length();
      var readBytes = 0;
      var lastReported = 0;
      // 解压按内容嗅探不按扩展名（gzip_sniff.dart）；进度
      // 按压缩侧已读字节算、4MB 节流；停滞超时 60 秒没
      // 读到新块判定卡住明示收尾，不无限卡。
      final counted = File(gzPath).openRead().map((chunk) {
        readBytes += chunk.length;
        if (readBytes - lastReported >= 4 * 1024 * 1024) {
          lastReported = readBytes;
          onProgress?.call(
            ActressSqlImportProgress(
              phase: '正在解压数据库',
              statements: readBytes,
              bytesRead: readBytes,
              totalBytes: totalBytes,
            ),
          );
        }
        return chunk;
      });
      await writeStreamBackpressured(
        maybeGunzipStream(counted),
        staging,
        isCancelled: isCancelled,
        stallTimeout: const Duration(seconds: 60),
      );
      onProgress?.call(
        ActressSqlImportProgress(
          phase: '正在解压数据库',
          statements: readBytes,
          bytesRead: readBytes,
          totalBytes: totalBytes,
        ),
      );
      if (!staging.existsSync() || staging.lengthSync() == 0) {
        return const ActressDbImportOutcome(
          ok: false,
          error: '解压 .db.gz 失败：解出来的文件为空',
        );
      }
      return await _importDb(
        pickedPath: stagingPath,
        importedPath: importedPath,
        closeDatabase: closeDatabase,
        sourceName: sourceName,
        onProgress: onProgress,
        isCancelled: isCancelled,
        origin: origin,
        moveStaging: true,
      );
    } on StreamCopyCancelled {
      return const ActressDbImportOutcome(ok: false, error: '导入已取消');
    } catch (e) {
      return ActressDbImportOutcome(
        ok: false,
        error: '解压 .db.gz 失败：${sanitizeImportFailureReason('$e')}',
      );
    } finally {
      try {
        if (staging.existsSync()) await staging.delete();
      } catch (_) {}
    }
  }

  Future<ActressDbImportOutcome> _importSql({
    required String sqlPath,
    required String importedPath,
    required Future<void> Function() closeDatabase,
    void Function(ActressSqlImportProgress)? onProgress,
    bool Function()? isCancelled,
    String? sourceName,
    String origin = 'import',
  }) async {
    // 增量包（首行 hongmeng-incremental 标记）：直合并现库
    // 秒级完成，不走整包临时库回放+换库。现库不存在时
    // 合并器明示先导整包。
    final incremental = await sniffIncrementalSql(sqlPath);
    if (incremental != null) {
      try {
        await closeDatabase().timeout(const Duration(seconds: 10));
      } catch (_) {}
      final merged = await applyIncrementalSql(
        sqlPath: sqlPath,
        dbPath: importedPath,
        header: incremental,
        onProgress: onProgress,
        isCancelled: isCancelled,
      );
      if (!merged.ok) {
        return ActressDbImportOutcome(
          ok: false,
          error: merged.error ?? '增量合并失败',
          needsReload: true,
        );
      }
      await _source.markActivated(
        origin: origin,
        libraryVersion: incremental.target,
      );
      return ActressDbImportOutcome(
        ok: true,
        videos: merged.videos,
        actresses: merged.actresses,
        playUrls: merged.playUrls,
        warnings: [
          '增量合并完成：新增作品 ${merged.addedVideos}、'
              '演员 ${merged.addedActresses}、'
              '播放链接 ${merged.addedPlayUrls}'
              '${merged.skipped > 0 ? '，跳过 ${merged.skipped} 条' : ''}',
        ],
        needsReload: true,
      );
    }
    final result = await _sqlImporter.importFile(
      sqlPath: sqlPath,
      dbPath: importedPath,
      closeDatabase: closeDatabase,
      onProgress: onProgress ?? (_) {},
      isCancelled: isCancelled,
    );
    var warnings = result.warnings;
    if (result.ok) {
      // 激活：回读新库版本字段落激活记录留痕（回读失败不挡
      // 激活，版本信息留空；版本字段不参与任何判定）。
      var info = const ActressLibraryVersionInfo();
      try {
        info = (await _dbVersionChecker(importedPath)
            .timeout(const Duration(seconds: 10)))
        .info;
      } catch (_) {}
      // 名单快路在激活通知前建好（汇总表+索引），进演员库首查
      // 不再现算全表（2026-12-15 加载超时定根）；建不上不
      // 挡激活，开库自愈还会再试。激活记录与 revision 通知
      // 必须排在建索引/登记分类之后（2026-12-15 立即更新
      // 定根）：此前先 markActivated 发通知，页面防抖 600ms
      // 就重建名单页撞上还在建索引/登记的半成品库（主连接
      // 已关、写连接占库），首查超时/空态后导入真完成却再
      // 没第二声通知，用户只能小退重进才出数据。
      onProgress?.call(
        ActressSqlImportProgress(
          phase: '正在建女优名单索引',
          statements: result.videos,
          bytesRead: 1,
          totalBytes: 1,
        ),
      );
      try {
        await ensureActressDbFastPaths(importedPath)
            .timeout(const Duration(seconds: 30));
      } catch (_) {
        // 建索引超 30 秒放后台单飞继续（开库自愈同 future），
        // 激活不死等（2027-01-02 换库处理完卡收尾）。
      }
      warnings = [
        ...warnings,
        ...await _autoRegisterMagnets(
          importedPath,
          sourceName ?? sqlPath.split('/').last.split('\\').last,
        ),
      ];
      await _source.markActivated(
        origin: origin,
        libraryVersion: info.libraryVersion,
        formatVersion: info.formatVersion,
        coreVersion: info.coreVersion,
      );
    }
    return ActressDbImportOutcome(
      ok: result.ok,
      error: result.error,
      videos: result.videos,
      actresses: result.actresses,
      playUrls: result.playUrls,
      warnings: warnings,
      needsReload: result.needsReload,
    );
  }

  /// 整库导入后的磁力分类自动登记（2026-11-28 用户令）：
  /// 合并库这类「自带磁力作品与分类、却没有磁力登记」的库，
  /// 落槽激活后按库内实际分类补登记，演员库分类栏才会显示
  /// 这些分类。登记失败不算导入失败（作品已落槽、已激活）：
  /// 记一条中文警告，打开演员库时还会自动再补一次。
  Future<List<String>> _autoRegisterMagnets(
    String importedPath,
    String sourceName,
  ) async {
    try {
      // 委托搬运后的磁力库存储（2026-11-30 整搬批切片 2B）：
      // 旧 autoRegisterMagnetCategoriesInDbFile 已随火蚁版
      // actress_magnet_library 退役，现口径是开库后调
      // SqfliteMagnetLibraryStore.ensureAutoRegistered。
      // 测试注入了 magnetDbOpener（ffi 直开）时用它开库、
      // 不走 sqflite 缺省路，与旧注入语义一致。
      final opener = _magnetDbOpener;
      final SqfliteMagnetLibraryStore store;
      if (opener != null) {
        store = SqfliteMagnetLibraryStore(await opener(importedPath));
      } else {
        store = await SqfliteMagnetLibraryStore.openPath(importedPath);
      }
      try {
        await store.ensureAutoRegistered(sourceName: sourceName);
      } finally {
        await store.close();
      }
      return const [];
    } catch (_) {
      return const ['磁力分类这次没登记上（不影响看库，打开演员库时会自动补登记）'];
    }
  }

  /// 外置文件导入激活：把外置槽当前文件（MYTV/db/女优库.db 或
  /// 其 SAF 镜像落点）当选中文件走 .db 同一条链（结构校验＋
  /// 拷入 imported 槽＋激活）。外置文件只读不写；
  /// 外置没绑定/文件不在回中文原因。
  Future<ActressDbImportOutcome> importExternalFile({
    required Future<void> Function() closeDatabase,
  }) async {
    final outcome = await _importExternalFile(closeDatabase: closeDatabase);
    _recordOutcome(outcome);
    return outcome;
  }

  Future<ActressDbImportOutcome> _importExternalFile({
    required Future<void> Function() closeDatabase,
  }) async {
    final externalPath = await _source.externalDbPath();
    if (externalPath.isEmpty) {
      return const ActressDbImportOutcome(
        ok: false,
        error: '外置库还没绑定：先授权 MYTV 文件夹或单个数据库文件，再点导入激活',
      );
    }
    final file = File(externalPath);
    if (!file.existsSync() || file.lengthSync() == 0) {
      return const ActressDbImportOutcome(
        ok: false,
        error: '外置库文件不存在或为空（MYTV/db/女优库.db），没法导入',
      );
    }
    final importedPath = await _source.importedDbPath();
    if (importedPath.isEmpty) {
      return const ActressDbImportOutcome(
        ok: false,
        error: '导入落点不可用，请稍后再试',
      );
    }
    return _importDb(
      pickedPath: externalPath,
      importedPath: importedPath,
      closeDatabase: closeDatabase,
    );
  }

  /// .db 先验后换：结构校验（只读开选中文件）→ 拷中转 → 旧
  /// imported 改名留 .bak → 中转改名就位 → 回读版本字段落
  /// 激活记录（留痕）。任一步失败 imported 原样不动（改名
  /// 失败且原文件已挪走时从 .bak 改名恢复）。
  Future<ActressDbImportOutcome> _importDb({
    required String pickedPath,
    required String importedPath,
    required Future<void> Function() closeDatabase,
    String? sourceName,
    void Function(ActressSqlImportProgress)? onProgress,
    bool Function()? isCancelled,
    String origin = 'import',
    // true = pickedPath 已是同目录 staging（FXPK/.db.gz
    // 解压直落），校验后改名换库，跳过整库复制一遍。
    bool moveStaging = false,
  }) async {
    // 每阶段都报进度（2026-12-14 126 导入卡死批）：校验/换库/
    // 登记都是大库上的慢活，不报阶段界面就冻在上一阶段文案，
    // 用户分不清慢还是死。bytesRead/totalBytes 用源文件大小，
    // 复制阶段逐块推进，其余阶段满格只换文案。
    final sourceBytes = () {
      try {
        return File(pickedPath).lengthSync();
      } catch (_) {
        return 0;
      }
    }();
    void reportPhase(String phase, {bool full = false, int count = 0}) {
      onProgress?.call(
        ActressSqlImportProgress(
          phase: phase,
          statements: count > 0 ? count : (full ? sourceBytes : 0),
          bytesRead: full ? sourceBytes : 0,
          totalBytes: sourceBytes,
        ),
      );
    }

    reportPhase('正在校验数据库');
    final validation = await _dbValidator(pickedPath);
    if (!validation.ok) {
      return ActressDbImportOutcome(
        ok: false,
        error: validation.error ?? '这个数据库不能用，已取消导入',
      );
    }
    final stagingPath = moveStaging
        ? pickedPath
        : '$importedPath.importing-db';
    final staging = File(stagingPath);
    final live = File(importedPath);
    final bak = File('$importedPath.bak');
    if (moveStaging) {
      // staging 已落盘就位，只核大小非空，改名换库在下。
      if (!staging.existsSync() || staging.lengthSync() == 0) {
        return const ActressDbImportOutcome(
          ok: false,
          error: '数据库文件不完整，请重试',
        );
      }
    } else try {
      await live.parent.create(recursive: true);
      if (staging.existsSync()) await staging.delete();
      // 落槽拷贝改流式（导入加固批）：File.copy 没有进度也
      // 没有取消，GB 级库拷起来界面无声卡死、取消不掉。流
      // 式拷贝逐块报进度查取消，半截目标自动删。
      final totalBytes = await File(pickedPath).length();
      await copyFileStreaming(
        File(pickedPath),
        staging,
        onProgressBytes: (copied) {
          onProgress?.call(
            ActressSqlImportProgress(
              phase: '正在复制数据库',
              statements: copied,
              bytesRead: copied,
              totalBytes: totalBytes,
            ),
          );
        },
        isCancelled: isCancelled,
      );
      // 拷完核大小：短一截的库换上去必坏，明示失败不换库。
      if (!staging.existsSync() || staging.lengthSync() != totalBytes) {
        try {
          if (staging.existsSync()) await staging.delete();
        } catch (_) {}
        return const ActressDbImportOutcome(
          ok: false,
          error: '复制数据库不完整，请确认存储空间充足后重试',
        );
      }
    } on StreamCopyCancelled {
      try {
        if (staging.existsSync()) await staging.delete();
      } catch (_) {}
      return const ActressDbImportOutcome(ok: false, error: '导入已取消');
    } on TimeoutException {
      try {
        if (staging.existsSync()) await staging.delete();
      } catch (_) {}
      return const ActressDbImportOutcome(
        ok: false,
        error: '复制数据库卡住超时（读或写长时间没动静），已停下，原库没动，请重试',
      );
    } catch (e) {
      try {
        if (staging.existsSync()) await staging.delete();
      } catch (_) {}
      return ActressDbImportOutcome(
        ok: false,
        error: '复制数据库失败：${sanitizeImportFailureReason('$e')}',
      );
    }
    reportPhase('正在换库', full: true, count: validation.works);
    // 换库（原子化，2026-11-29 批）：先关主库连接（读库层随
    // 后按新文件重开），旧 imported 改名成 .bak 再让中转改名
    // 就位——不再整份拷贝旧库、更没有旧实现「删 live 再改名」
    // 之间那段 live 缺失的窗口（进程恰在那段被杀，旧库与新
    // 库一起丢）。进程若在两步改名之间被杀，live 缺失但
    // .bak 完好，ActressDbSource.status() 会先恢复再解析。
    try {
      // 关主连接最多等 10 秒（2027-01-02 正在换库已处理
      // 1473709 条卡住定根）：在途重查询/汇总重建占锁时
      // sqflite close 无限等在途操作，换库永不落终局。
      // 超时照样改名换库（旧连接指向已改名的 .bak，
      // 新查询重开新文件），不让收尾死等。
      await closeDatabase().timeout(const Duration(seconds: 10));
    } catch (_) {}
    final hadLive = live.existsSync();
    try {
      if (hadLive) {
        if (bak.existsSync()) await bak.delete();
        await live.rename(bak.path);
      }
      await staging.rename(importedPath);
    } catch (e) {
      // 换库失败：原文件还在就不动；已被挪走就改名恢复。
      if (!live.existsSync() && hadLive && bak.existsSync()) {
        try {
          await bak.rename(importedPath);
        } catch (_) {}
      }
      try {
        if (staging.existsSync()) await staging.delete();
      } catch (_) {}
      return ActressDbImportOutcome(
        ok: false,
        error: '换库失败：${sanitizeImportFailureReason('$e')}（已恢复原导入库）',
        needsReload: true,
      );
    }
    // 回读新库版本字段落激活记录留痕（回读失败不挡激活，
    // 版本信息留空；版本字段不参与任何判定）。
    var info = const ActressLibraryVersionInfo();
    try {
      info = (await _dbVersionChecker(importedPath)
            .timeout(const Duration(seconds: 10)))
        .info;
    } catch (_) {}
    // 激活记录与 revision 通知排在建索引/登记分类之后
    // （2026-12-15 立即更新定根，与 .sql 路同口径）：通知
    // 是「库已就绪、页面立即刷新」的信号，先发会让页面在
    // 半成品库上首查超时/空态，导完又没第二声通知。
    reportPhase('正在建女优名单索引', full: true, count: validation.works);
    try {
        await ensureActressDbFastPaths(importedPath)
            .timeout(const Duration(seconds: 30));
      } catch (_) {
        // 建索引超 30 秒放后台单飞继续（开库自愈同 future），
        // 激活不死等（2027-01-02 换库处理完卡收尾）。
      }
    // 官方在线包分类已在库内（videos.category），磁力分类
    // 登记是给外来合并库补登记的——官方包每次全量扫分类
    // 登记纯属白等（2027-01-02 用户问为什么重新登记分类），
    // origin=online 或 yyk vN 版直接跳过。
    final isOfficialPackage =
        origin == 'online' ||
        RegExp(r'^v\d+$').hasMatch(info.libraryVersion.trim());
    final regWarnings = isOfficialPackage
        ? const <String>[]
        : await () async {
            reportPhase('正在登记分类（大库要等一会儿）', full: true, count: validation.works);
            return _autoRegisterMagnets(
              importedPath,
              sourceName ?? pickedPath.split('/').last.split('\\').last,
            );
          }();
    await _source.markActivated(
      origin: origin,
      libraryVersion: info.libraryVersion,
      formatVersion: info.formatVersion,
      coreVersion: info.coreVersion,
    );
    return ActressDbImportOutcome(
      ok: true,
      videos: validation.works,
      warnings: regWarnings,
      needsReload: true,
    );
  }

  /// 收件文件落点（管理页选完文件先拷到这，再走导入）：与
  /// imported 槽同目录（私有目录内），导入完由调用方删。
  Future<File> inboxFileFor(String pickedName) async {
    final importedPath = await _source.importedDbPath();
    final dir = Directory(path.dirname(importedPath));
    await dir.create(recursive: true);
    return File(
      path.join(
        dir.path,
        'inbox_${DateTime.now().microsecondsSinceEpoch}_$pickedName',
      ),
    );
  }
}


class _ImportDigestSink implements Sink<Digest> {
  Digest? _digest;
  Digest get digest => _digest!;
  @override
  void add(Digest data) => _digest = data;
  @override
  void close() {}
}
