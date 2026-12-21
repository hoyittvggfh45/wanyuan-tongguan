import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as path;

import 'actress_db_export.dart';
import 'actress_db_kind.dart';
import 'actress_direct_db_import.dart';
import 'actress_db_meta.dart';
import 'actress_magnet_library.dart';
import 'actress_spreadsheet.dart';
import 'actress_sql_import.dart';
import 'actress_table_update.dart';
import 'import_job_service.dart' show ImportKeepAlive;

/// 演员库数据库任务控制器（应用级常驻，2026-11-25 用户令：
/// 导入能离开页面在后台慢慢导）。
///
/// 管三类任务的运行状态：.sql 导入、表格导入更新、导出。三者
/// 共用一个互斥：任一任务在跑时，其它任务与删库/恢复备份都被
/// 拦下（见 [busy]），不许写一半打架。
///
/// 状态不绑任何页面生命周期：页面关掉任务照跑；页面回来从这里
/// 读进度与结果。[swapGeneration] 每成功换一次库 +1，页面用它
/// 判断要不要重读列表；导完的结果通过 [consumeImportNotice]
/// 一次性消费（活着的页面立刻弹提示，没活着的页面下次打开补弹）。
///
/// 后台保活（2026-12-21 用户令：数据库导入时后台切换软件
/// 界面到其他界面导入会失败）：本控制器此前只有应用内后台、
/// 没有原生承载，切到别的 App/锁屏就被容器暂停或杀掉。本批
/// 全部任务（认库/.sql 导入/直导/磁力/表格/导出）统一经
/// [ImportKeepAlive] 引用计数持有原生前台服务＋唤醒锁，与
/// 统一导入口共用同一计数，段间不停服务。系统仍强杀进程时
/// 中断是安全的：导入写的是临时库，旧库完好无损，重新导
/// 即可；本控制器不承诺进程被杀还能续导。
class ActressDbTaskController extends ChangeNotifier {
  ActressDbTaskController();

  /// 应用级单例：列表页、数据库管理页共用这一个。
  static final ActressDbTaskController instance = ActressDbTaskController();

  // ---------------------------------------------------------------------
  // 可替换的构造口（测试注入假执行器/假存储用，生产走默认）。
  // ---------------------------------------------------------------------
  ActressSqlImporter Function() importerFactory = () => ActressSqlImporter();
  ActressDirectDbImporter Function() directDbImporterFactory =
      () => ActressDirectDbImporter();
  Future<ActressTableStore> Function(String dbPath) tableStoreOpener =
      (dbPath) => SqfliteActressTableStore.openPath(dbPath);
  Future<ActressExportStore> Function(String dbPath) exportStoreOpener =
      (dbPath) => SqfliteActressExportStore.openPath(dbPath);
  Future<MagnetLibraryStore> Function(String dbPath) magnetStoreOpener =
      (dbPath) => SqfliteMagnetLibraryStore.openPath(dbPath);
  Future<void> Function(ActressDbImportMeta meta) saveMeta =
      saveActressDbImportMeta;

  /// 前台保活计数（生产共用 ImportKeepAlive.shared，测试可
  /// 注入假桥计数版断言 acquire/release 配平）。
  ImportKeepAlive keepAlive = ImportKeepAlive.shared;

  void _fgAcquire(String text) => unawaited(keepAlive.acquire(text));

  void _fgUpdate(String text, double fraction) =>
      unawaited(keepAlive.update(text, fraction));

  void _fgRelease({required bool success, required String text}) =>
      unawaited(keepAlive.release(success: success, text: text));

  // ---------------------------------------------------------------------
  // .sql 导入状态
  // ---------------------------------------------------------------------
  bool sqlImportRunning = false;
  ActressSqlImportProgress? sqlImportProgress;
  ActressSqlImportResult? sqlImportResult;
  String? sqlImportSourceName;
  bool _sqlCancelRequested = false;

  /// 选中的 .sql 文件转存到应用文档目录后的路径（安卓兼容批
  /// 2026-11-26）：file_picker 在安卓上先把所选文件整份拷进应用
  /// 缓存目录再回路径，导入要流式读几分钟，期间系统清缓存、
  /// 用户清空间都会让源文件消失、导入半路断掉。开始导入前先
  /// 把文件转存到文档目录（与工作库同目录）再导，源文件就不
  /// 受缓存清理影响。导入成功后删掉；失败/取消时保留并置
  /// [stagedSqlAvailable]，管理页可一键用它重试，不用重新选
  /// 文件（也不用再等选择器拷一遍大文件）。
  String? stagedSqlPath;
  bool stagedSqlAvailable = false;

  /// 成功换库次数（页面据此判断要不要重读列表）。
  int swapGeneration = 0;

  /// 数据代次：任何会改库/换库的动作（导入换库、表格更新、管理页
  /// 恢复/删除）成功后 +1。列表页监听它自动清缓存重读，不用用户
  /// 重启或手动重进（2026-11-25 用户令：导入数据库自动刷新）。
  int dataGeneration = 0;

  /// 外部动作（管理页删除/恢复）改完库后调：代次 +1 并通知监听方
  /// 自动刷新。控制器自管的导入/表格更新成功时内部也会调。
  void notifyDbMutated() {
    dataGeneration++;
    notifyListeners();
  }

  ActressSqlImportResult? _pendingImportNotice;

  // ---------------------------------------------------------------------
  // 表格导入更新状态
  // ---------------------------------------------------------------------
  bool tableUpdateRunning = false;
  int tableUpdateDone = 0;
  int tableUpdateTotal = 0;
  ActressTableUpdateResult? tableUpdateResult;
  bool _tableCancelRequested = false;

  // ---------------------------------------------------------------------
  // 磁力分类库并存导入状态（2026-11-27）
  // ---------------------------------------------------------------------
  bool magnetImportRunning = false;
  ActressSqlImportProgress? magnetImportProgress;
  MagnetMergeResult? magnetImportResult;
  String? magnetImportError;
  bool _magnetCancelRequested = false;

  // ---------------------------------------------------------------------
  // 导出状态
  // ---------------------------------------------------------------------
  bool exportRunning = false;
  int exportDone = 0;
  int exportTotal = 0;
  ActressExportFormat? exportFormat;
  ActressExportResult? exportResult;
  bool _exportCancelRequested = false;

  // ---------------------------------------------------------------------
  // 统一导入口的文件识别状态（2026-11-28）
  // ---------------------------------------------------------------------
  bool detectRunning = false;
  double? detectFraction;

  /// 任一任务在跑（删库/恢复/开新任务的拦截口径）。
  bool get busy =>
      sqlImportRunning ||
      tableUpdateRunning ||
      exportRunning ||
      magnetImportRunning ||
      detectRunning;

  String get busyLabel {
    if (sqlImportRunning) return '正在导入数据库';
    if (tableUpdateRunning) return '正在用表格更新数据库';
    if (exportRunning) return '正在导出数据库';
    if (magnetImportRunning) return '正在导入磁力分类库';
    if (detectRunning) return '正在识别文件';
    return '';
  }

  /// 统一导入口的识别一步：流式扫一遍文件内容，认出是女优库、
  /// 磁力分类库、站点库还是认不出（见 actress_db_kind.dart）。
  /// 识别期间 [busy] 为真，进度走 [detectFraction]（按已读字节）。
  /// 文件损坏解不开时原样抛错，调用方用 friendlySqlImportError
  /// 翻成中文，不在这里吞。
  Future<ActressDbFileKind> detectDbFileKind(String filePath) async {
    detectRunning = true;
    detectFraction = null;
    notifyListeners();
    _fgAcquire('正在识别数据库文件…');
    var lastReportedPercent = -1;
    try {
      return await detectActressDbFileKind(
        filePath,
        onProgress: (fraction) {
          final percent = (fraction * 100).floor();
          if (percent == lastReportedPercent) return;
          lastReportedPercent = percent;
          detectFraction = fraction;
          notifyListeners();
          _fgUpdate('正在识别数据库文件…$percent%', fraction);
        },
      );
    } finally {
      detectRunning = false;
      detectFraction = null;
      notifyListeners();
      // 认库只是分段流程的一段：释放只减计数，页面拷贝段/
      // 后续导入段还持有时服务不停（见 ImportKeepAlive）。
      _fgRelease(success: true, text: '数据库文件识别完成');
    }
  }

  /// 取走待弹的导入完成提示（只消费一次）。
  ActressSqlImportResult? consumeImportNotice() {
    final notice = _pendingImportNotice;
    _pendingImportNotice = null;
    return notice;
  }

  bool get hasPendingImportNotice => _pendingImportNotice != null;

  // ---------------------------------------------------------------------
  // .sql 导入（后台）
  // ---------------------------------------------------------------------

  /// 开始 .sql 导入。已有任务在跑时返回 null（调用方提示即可）。
  /// [onSwapped] 在换库成功后调（页面清缓存/重读列表用）；页面
  /// 已销毁时传进来的回调自己负责守卫，控制器照调不误。
  Future<ActressSqlImportResult?> startSqlImport({
    required String sqlPath,
    required String dbPath,
    required Future<void> Function() closeDatabase,
    Future<void> Function(ActressSqlImportResult result)? onSwapped,
    Future<void> Function()? onImportFailed,
  }) async {
    if (busy) return null;
    sqlImportRunning = true;
    sqlImportProgress = null;
    sqlImportResult = null;
    sqlImportSourceName = path.basename(sqlPath);
    _sqlCancelRequested = false;
    notifyListeners();
    _fgAcquire('正在导入数据库：$sqlImportSourceName');
    // 转存暂存（见 stagedSqlPath 说明）：转存失败（空间不够等）
    // 不拦导入，退回原路径照常导、失败口径不变。
    var effectiveSqlPath = sqlPath;
    String? stagedPath;
    try {
      final lower = sqlPath.toLowerCase();
      final ext = lower.endsWith('.sql.gz')
          ? '.sql.gz'
          : lower.endsWith('.gz')
          ? '.gz'
          : '.sql';
      final candidate = path.join(path.dirname(dbPath), '女优库待导入$ext');
      if (path.normalize(sqlPath) == path.normalize(candidate)) {
        stagedPath = candidate; // 重试的就是暂存文件本身，不自拷。
      } else {
        await File(sqlPath).copy(candidate);
        stagedPath = candidate;
      }
      effectiveSqlPath = candidate;
      stagedSqlPath = candidate;
      stagedSqlAvailable = true;
    } catch (_) {
      // 转存失败：用原路径导。
    }
    var result = await importerFactory().importFile(
      sqlPath: effectiveSqlPath,
      dbPath: dbPath,
      closeDatabase: closeDatabase,
      onProgress: (progress) {
        sqlImportProgress = progress;
        notifyListeners();
        _fgUpdate(
          '${progress.phase}…已处理 ${progress.statements} 条',
          progress.fraction,
        );
      },
      isCancelled: () => _sqlCancelRequested,
    );
    result = _withFriendlyError(result);
    // 暂存收尾：成功删掉清状态；失败/取消留着供一键重试（文件
    // 已不在了就把状态清掉，别让管理页给出点了必死的重试）。
    if (stagedPath != null) {
      if (result.ok) {
        try {
          await File(stagedPath).delete();
        } catch (_) {}
        if (stagedSqlPath == stagedPath) {
          stagedSqlPath = null;
          stagedSqlAvailable = false;
        }
      } else {
        stagedSqlAvailable = await File(stagedPath).exists();
        if (!stagedSqlAvailable && stagedSqlPath == stagedPath) {
          stagedSqlPath = null;
        }
      }
    }
    sqlImportRunning = false;
    sqlImportProgress = null;
    sqlImportResult = result;
    if (result.ok) {
      swapGeneration++;
      dataGeneration++;
      // 换上的是新库：旧库上的磁力/表格结果即刻作废。
      clearDbScopedResults();
      _pendingImportNotice = result;
      await saveMeta(
        ActressDbImportMeta(
          sourceName: sqlImportSourceName ?? '',
          importedAtMillis: DateTime.now().millisecondsSinceEpoch,
          videos: result.videos,
          actresses: result.actresses,
          playUrls: result.playUrls,
        ),
      );
      // 整库导入后自动登记磁力分类（合并库自带磁力线路时）：
      // 登记失败不算导入失败（打开库时还会按文件戳补登记）。
      await _autoRegisterMagnetsAfterImport(
        dbPath,
        sqlImportSourceName ?? '',
      );
      if (onSwapped != null) {
        try {
          await onSwapped(result);
        } catch (_) {
          // 页面侧收尾失败不改导入已成功的事实。
        }
      }
    } else if (result.error != null &&
        !result.error!.startsWith('已取消')) {
      _pendingImportNotice = result;
      // 导入失败（不是用户取消）：页面侧收尾——重开数据库
      // 时若有 MYTV/db 本地兜底库可用，开库层会自动落兜底
      // （2026-11-29 用户令：导入失败有本地，不许停在失败
      // 页干瞪眼），演员库不至于空着。
      if (onImportFailed != null) {
        try {
          await onImportFailed();
        } catch (_) {
          // 兜底收尾失败不改导入已失败的事实。
        }
      }
    }
    notifyListeners();
    _fgRelease(
      success: result.ok,
      text: result.ok ? '数据库导入完成' : '数据库导入失败',
    );
    return result;
  }

  /// 开始 .db / .db.gz 直导（2026-11-29 安卓版本适配批）：
  /// 与 [startSqlImport] 平行的一条路，共用同一套状态字段
  /// （进度/结果/暂存/代次/完成提示），只把执行器换成直导器
  /// （解压→魔数复核→只读校验→换库，见
  /// actress_direct_db_import.dart）。暂存文件名保留 .db 后缀，
  /// 失败后一键重试时识别层按内容魔数仍认得出是二进制库。
  Future<ActressSqlImportResult?> startDirectDbImport({
    required String sourcePath,
    required String dbPath,
    required Future<void> Function() closeDatabase,
    Future<void> Function(ActressSqlImportResult result)? onSwapped,
    Future<void> Function()? onImportFailed,
  }) async {
    if (busy) return null;
    sqlImportRunning = true;
    sqlImportProgress = null;
    sqlImportResult = null;
    sqlImportSourceName = path.basename(sourcePath);
    _sqlCancelRequested = false;
    notifyListeners();
    _fgAcquire('正在导入数据库：$sqlImportSourceName');
    // 转存暂存：与 SQL 路同理（源文件不受缓存清理影响），
    // 转存失败不拦导入、退回原路径。
    var effectivePath = sourcePath;
    String? stagedPath;
    try {
      final lower = sourcePath.toLowerCase();
      final ext = lower.endsWith('.db.gz')
          ? '.db.gz'
          : lower.endsWith('.gz')
          ? '.gz'
          : '.db';
      final candidate = path.join(path.dirname(dbPath), '女优库待导入$ext');
      if (path.normalize(sourcePath) == path.normalize(candidate)) {
        stagedPath = candidate;
      } else {
        await File(sourcePath).copy(candidate);
        stagedPath = candidate;
      }
      effectivePath = candidate;
      stagedSqlPath = candidate;
      stagedSqlAvailable = true;
    } catch (_) {
      // 转存失败：用原路径导。
    }
    var result = await directDbImporterFactory().importFile(
      sourcePath: effectivePath,
      dbPath: dbPath,
      closeDatabase: closeDatabase,
      onProgress: (progress) {
        sqlImportProgress = progress;
        notifyListeners();
        _fgUpdate(
          '${progress.phase}…已处理 ${progress.statements} 条',
          progress.fraction,
        );
      },
      isCancelled: () => _sqlCancelRequested,
    );
    result = _withFriendlyError(result);
    if (stagedPath != null) {
      if (result.ok) {
        try {
          await File(stagedPath).delete();
        } catch (_) {}
        if (stagedSqlPath == stagedPath) {
          stagedSqlPath = null;
          stagedSqlAvailable = false;
        }
      } else {
        stagedSqlAvailable = await File(stagedPath).exists();
        if (!stagedSqlAvailable && stagedSqlPath == stagedPath) {
          stagedSqlPath = null;
        }
      }
    }
    sqlImportRunning = false;
    sqlImportProgress = null;
    sqlImportResult = result;
    if (result.ok) {
      swapGeneration++;
      dataGeneration++;
      clearDbScopedResults();
      _pendingImportNotice = result;
      await saveMeta(
        ActressDbImportMeta(
          sourceName: sqlImportSourceName ?? '',
          importedAtMillis: DateTime.now().millisecondsSinceEpoch,
          videos: result.videos,
          actresses: result.actresses,
          playUrls: result.playUrls,
        ),
      );
      await _autoRegisterMagnetsAfterImport(
        dbPath,
        sqlImportSourceName ?? '',
      );
      if (onSwapped != null) {
        try {
          await onSwapped(result);
        } catch (_) {
          // 页面侧收尾失败不改导入已成功的事实。
        }
      }
    } else if (result.error != null &&
        !result.error!.startsWith('已取消')) {
      _pendingImportNotice = result;
      if (onImportFailed != null) {
        try {
          await onImportFailed();
        } catch (_) {
          // 兜底收尾失败不改导入已失败的事实。
        }
      }
    }
    notifyListeners();
    _fgRelease(
      success: result.ok,
      text: result.ok ? '数据库导入完成' : '数据库导入失败',
    );
    return result;
  }

  void cancelSqlImport() {
    if (sqlImportRunning) _sqlCancelRequested = true;
  }

  // 火蚁的共池站点段落位（PoolSiteLanding.synchronize）在凡人
  // 无等价宿主，整搬时已摘除，见 actress_sql_import.dart 方法头。

  /// 整库导入成功后的磁力分类自动登记：新库里自带磁力线路
  /// （合并库）时，把磁力作品按实际分类登记进来源登记表，
  /// 分类栏才能按磁力口径出分类。登记是纯追加、只补缺；
  /// 失败吞掉不改导入已成功的事实（存量打开时还会补一次）。
  Future<void> _autoRegisterMagnetsAfterImport(
    String dbPath,
    String sourceName,
  ) async {
    try {
      final store = await magnetStoreOpener(dbPath);
      try {
        await store.ensureAutoRegistered(sourceName: sourceName);
      } finally {
        await store.close();
      }
    } catch (_) {
      // 登记没成不算导入失败，见方法头。
    }
  }

  /// 库被换掉/删掉/恢复后，之前各任务的结果都是对旧库说的，
  /// 一并清掉：管理页只按当前库的真实状态显示，别再出现「刚说
  /// 导入了 11 个磁力分类、又说还没导入过」的同屏打架
  /// （2026-11-28 用户手机实报）。换库成功时内部自动调，管理页
  /// 删库/恢复备份后也要调。
  void clearDbScopedResults() {
    magnetImportResult = null;
    magnetImportError = null;
    tableUpdateResult = null;
  }

  /// 导入失败原因的用户话术（安卓兼容批 2026-11-26）：底层错误
  /// 里认得出是基础设施故障的两类（存储空间不足、源文件读不到）
  /// 翻成能照着做的中文；其余原样——导入器给的原因本身已是
  /// 中文结论（缺表、没作品之类），不许在这层改写掉。
  /// 2026-11-28 补：格式类异常（gzip/UTF-8 解码，FormatException
  /// 一族）统一翻成「文件损坏或下载不完整」；StateError 的英文
  /// 前缀 Bad state: 剥掉，只留里面的中文结论。
  static String friendlySqlImportError(String error) {
    var result = error;
    if (result.toLowerCase().startsWith('bad state: ')) {
      result = result.substring('bad state: '.length);
    }
    final text = result.toLowerCase();
    if (text.contains('formatexception')) {
      return actressSqlFileDamagedMessage;
    }
    if (text.contains('no space left') ||
        text.contains('disk full') ||
        text.contains('sqlite_full') ||
        text.contains('code 28')) {
      return '手机存储空间不足，导入没能完成。先清出空间再重试，原数据库没有改动';
    }
    if (text.contains('no such file') || text.contains('file not found')) {
      return '读取所选文件失败（文件可能被移动、删除或缓存被清理）。重新选一次文件再导入';
    }
    // 2026-11-29 安卓版本适配批补齐（终端用户只会说「报错」，
    // 英文异常原文一律不许露到界面）：
    // 空值强解崩溃——内部有一处数据没对上，已知案子（作品表
    // 没地址列）导入器侧已改成中文拒收，这里是其余漏网的兜底。
    if (text.contains('null check operator')) {
      return '导入没能完成：这份文件有一处结构没认出来，导入停下了。原数据库没有改动，换一份完整的数据库文件再导一次';
    }
    // 解压类异常的其它渲染形态（平台侧/旧版本可能把 gzip 解码
    // 失败报成 ZLibException，原文不含 FormatException 字样，
    // 旧规则会漏）——与格式损坏同口径。
    if (text.contains('zlibexception')) {
      return actressSqlFileDamagedMessage;
    }
    // 读文件被系统拒绝（安卓 11+ 没给所有文件访问权限、或文件
    // 在别的应用的私有目录里时最常见）：给出路，别只说失败。
    if (text.contains('permission denied') ||
        text.contains('eacces') ||
        text.contains('errno = 13') ||
        text.contains('pathaccessexception')) {
      return '系统不让读这个文件（没有读取权限）。安卓 11 以上：到系统设置 → 应用 → 鸿蒙视界 → 权限里打开「所有文件访问权限」；或者把文件先放进手机的「下载」文件夹，再重新选一次导入';
    }
    if (text.contains('timeoutexception')) {
      return '读取文件超时，导入没能完成。原数据库没有改动，重新导一次试试';
    }
    // 其余文件系统异常一律泛化成中文，不露英文原文。
    if (text.contains('filesystemexception')) {
      return '读取或写入文件失败，导入没能完成。确认手机空间够用、文件还在原处，再重新导一次（原数据库没有改动）';
    }
    return result;
  }

  ActressSqlImportResult _withFriendlyError(ActressSqlImportResult result) {
    final error = result.error;
    if (result.ok || error == null) return result;
    final friendly = friendlySqlImportError(error);
    if (friendly == error) return result;
    return ActressSqlImportResult(
      ok: false,
      error: friendly,
      videos: result.videos,
      actresses: result.actresses,
      playUrls: result.playUrls,
      covers: result.covers,
      avatars: result.avatars,
      skipped: result.skipped,
      skippedStatements: result.skippedStatements,
      skippedStatementTables: result.skippedStatementTables,
      skippedStatementSample: result.skippedStatementSample,
      warnings: result.warnings,
      needsReload: result.needsReload,
    );
  }

  // ---------------------------------------------------------------------
  // 表格导入更新
  // ---------------------------------------------------------------------

  Future<ActressTableUpdateResult?> startTableUpdate({
    required String filePath,
    required String dbPath,
  }) async {
    if (busy) return null;
    tableUpdateRunning = true;
    tableUpdateDone = 0;
    tableUpdateTotal = 0;
    tableUpdateResult = null;
    _tableCancelRequested = false;
    notifyListeners();
    _fgAcquire('正在用表格更新数据库：${path.basename(filePath)}');
    ActressTableUpdateResult result;
    ActressTableStore? store;
    try {
      if (!await File(dbPath).exists()) {
        result = const ActressTableUpdateResult(
          ok: false,
          error: '还没有数据库：先导入 .sql 数据库再用表格更新',
        );
      } else {
        final bytes = await File(filePath).readAsBytes();
        final isXlsx = filePath.toLowerCase().endsWith('.xlsx');
        final rows = spreadsheetRowsFromBytes(bytes, isXlsx: isXlsx);
        tableUpdateTotal = rows.length;
        store = await tableStoreOpener(dbPath);
        result = await const ActressTableUpdater().apply(
          store: store,
          rows: rows,
          onProgress: (done, total) {
            tableUpdateDone = done;
            tableUpdateTotal = total;
            notifyListeners();
            _fgUpdate(
              '正在用表格更新数据库…$done/$total',
              total <= 0 ? 0 : done / total,
            );
          },
          isCancelled: () => _tableCancelRequested,
        );
      }
    } catch (e) {
      result = ActressTableUpdateResult(
        ok: false,
        error: friendlySqlImportError(e.toString().split('\n').first),
      );
    } finally {
      try {
        final opened = store;
        if (opened is SqfliteActressTableStore) await opened.close();
      } catch (_) {}
      tableUpdateRunning = false;
      notifyListeners();
    }
    tableUpdateResult = result;
    if (result.ok) dataGeneration++;
    notifyListeners();
    _fgRelease(
      success: result.ok,
      text: result.ok ? '数据库更新完成' : '数据库更新失败',
    );
    return result;
  }

  void cancelTableUpdate() {
    if (tableUpdateRunning) _tableCancelRequested = true;
  }

  // ---------------------------------------------------------------------
  // 磁力分类库并存导入（2026-11-27 用户令）
  // ---------------------------------------------------------------------

  /// 并存导入一个磁力分类 .sql：先用整库导入器把 .sql 验过并
  /// 落成临时库（缺表/没作品/坏语句在这一步按整库口径拦下，
  /// 主库一字不动），再由 [MagnetLibraryStore] 并存合并进主
  /// 库——主库已有作品一行不覆盖，只新增。库名＝所选文件名
  /// 去后缀，演员库分类栏随之多出这个分类。
  Future<MagnetMergeResult?> startMagnetImport({
    required String sqlPath,
    required String dbPath,
    Future<void> Function(MagnetMergeResult result)? onMerged,
  }) async {
    if (busy) return null;
    magnetImportRunning = true;
    magnetImportProgress = null;
    magnetImportResult = null;
    magnetImportError = null;
    _magnetCancelRequested = false;
    notifyListeners();
    _fgAcquire('正在导入磁力分类库：${path.basename(sqlPath)}');
    final name = magnetLibraryNameOfFile(sqlPath);
    final sourceName = path.basename(sqlPath);
    final stagingPath = path.join(path.dirname(dbPath), '.magnet-staging.db');
    MagnetMergeResult result;
    MagnetLibraryStore? store;
    try {
      if (!await File(dbPath).exists()) {
        result = const MagnetMergeResult(
          ok: false,
          error: '还没有女优库：先用「导入数据库」导入女优库，再导入磁力分类库',
        );
      } else {
        final staged = await importerFactory().importFile(
          sqlPath: sqlPath,
          dbPath: stagingPath,
          closeDatabase: () async {},
          onProgress: (progress) {
            magnetImportProgress = progress;
            notifyListeners();
            _fgUpdate(
              '${progress.phase}…已处理 ${progress.statements} 条',
              progress.fraction,
            );
          },
          isCancelled: () => _magnetCancelRequested,
        );
        if (!staged.ok) {
          result = MagnetMergeResult(
            ok: false,
            error: friendlySqlImportError(staged.error ?? '文件校验没通过'),
          );
        } else {
          store = await magnetStoreOpener(dbPath);
          result = await store.mergeFromStaging(
            stagingPath: stagingPath,
            name: name,
            sourceName: sourceName,
          );
        }
      }
    } catch (e) {
      result = MagnetMergeResult(
        ok: false,
        error: friendlySqlImportError(e.toString().split('\n').first),
      );
    } finally {
      try {
        await store?.close();
      } catch (_) {}
      // 临时库与它的备份/日志残件一律清掉，不留垃圾。
      for (final leftover in [
        stagingPath,
        '$stagingPath.bak',
        '$stagingPath-wal',
        '$stagingPath-journal',
      ]) {
        try {
          final file = File(leftover);
          if (await file.exists()) await file.delete();
        } catch (_) {}
      }
      magnetImportRunning = false;
      magnetImportProgress = null;
      notifyListeners();
    }
    magnetImportResult = result;
    magnetImportError = result.ok ? null : result.error;
    _fgRelease(
      success: result.ok,
      text: result.ok ? '磁力分类库导入完成' : '磁力分类库导入失败',
    );
    if (result.ok) {
      dataGeneration++;
      if (onMerged != null) {
        try {
          await onMerged(result);
        } catch (_) {
          // 页面侧收尾失败不改导入已成功的事实。
        }
      }
    }
    notifyListeners();
    return result;
  }

  void cancelMagnetImport() {
    if (magnetImportRunning) _magnetCancelRequested = true;
  }

  // ---------------------------------------------------------------------
  // 导出
  // ---------------------------------------------------------------------

  /// 开始导出。.db 是直接拷库文件：先 [closeDatabase] 关库再拷、
  /// 拷完 [reloadDatabase] 重开；其余格式走只读连接流式写。
  /// 文件落在 [outDir]，文件名带时间戳；结果里有完整路径。
  Future<ActressExportResult?> startExport({
    required ActressExportFormat format,
    required String dbPath,
    required String outDir,
    required Future<void> Function() closeDatabase,
    required Future<void> Function() reloadDatabase,
  }) async {
    if (busy) return null;
    exportRunning = true;
    exportDone = 0;
    exportTotal = 0;
    exportFormat = format;
    exportResult = null;
    _exportCancelRequested = false;
    notifyListeners();
    _fgAcquire('正在导出数据库…');
    ActressExportResult result;
    try {
      final dbFile = File(dbPath);
      if (!await dbFile.exists() || await dbFile.length() == 0) {
        result = const ActressExportResult(
          ok: false,
          error: '还没有数据库：先导入 .sql 数据库再导出',
        );
      } else {
        final stamp = DateTime.now();
        final name =
            '女优库导出_'
            '${stamp.year}${_pad(stamp.month)}${_pad(stamp.day)}_'
            '${_pad(stamp.hour)}${_pad(stamp.minute)}${_pad(stamp.second)}'
            '${format.extension}';
        final outPath = path.join(outDir, name);
        if (format == ActressExportFormat.db) {
          result = await _exportDbFile(
            dbPath: dbPath,
            outPath: outPath,
            closeDatabase: closeDatabase,
            reloadDatabase: reloadDatabase,
          );
        } else {
          final store = await exportStoreOpener(dbPath);
          try {
            const exporter = ActressDbExporter();
            if (format == ActressExportFormat.sql ||
                format == ActressExportFormat.sqlGz) {
              result = await exporter.exportSql(
                store: store,
                outPath: outPath,
                compressed: format == ActressExportFormat.sqlGz,
                onProgress: _onExportProgress,
                isCancelled: () => _exportCancelRequested,
              );
            } else {
              result = await exporter.exportSpreadsheet(
                store: store,
                outPath: outPath,
                xlsx: format == ActressExportFormat.xlsx,
                onProgress: _onExportProgress,
                isCancelled: () => _exportCancelRequested,
              );
            }
          } finally {
            try {
              await store.close();
            } catch (_) {}
          }
        }
      }
    } catch (e) {
      result = ActressExportResult(
        ok: false,
        error: friendlySqlImportError(e.toString().split('\n').first),
      );
    }
    exportRunning = false;
    exportResult = result;
    notifyListeners();
    _fgRelease(
      success: result.ok,
      text: result.ok ? '数据库导出完成' : '数据库导出失败',
    );
    return result;
  }

  Future<ActressExportResult> _exportDbFile({
    required String dbPath,
    required String outPath,
    required Future<void> Function() closeDatabase,
    required Future<void> Function() reloadDatabase,
  }) async {
    final outFile = File(outPath);
    try {
      await closeDatabase();
      await File(dbPath).copy(outPath);
      return ActressExportResult(
        ok: true,
        path: outPath,
        bytes: await outFile.length(),
        rows: 0,
      );
    } catch (e) {
      try {
        if (await outFile.exists()) await outFile.delete();
      } catch (_) {}
      return ActressExportResult(
        ok: false,
        error: friendlySqlImportError(e.toString().split('\n').first),
      );
    } finally {
      try {
        await reloadDatabase();
      } catch (_) {}
    }
  }

  void _onExportProgress(int done, int total) {
    exportDone = done;
    exportTotal = total;
    notifyListeners();
    _fgUpdate('正在导出数据库…$done/$total', total <= 0 ? 0 : done / total);
  }

  void cancelExport() {
    if (exportRunning) _exportCancelRequested = true;
  }

  static String _pad(int value) => value.toString().padLeft(2, '0');
}
