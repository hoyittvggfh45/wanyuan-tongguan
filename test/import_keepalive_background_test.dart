// 数据库导入后台保活批测试（2026-12-21 用户令：数据库导入
// 时后台切换软件界面到其他界面导入会失败）。
//
// 钉三件：
// - ImportKeepAlive 引用计数：首个持有者才 start、最后一个
//   释放才 stop，分段流程（拷贝→认库→导入）段间不停服务；
// - ActressDbTaskController 此前无原生承载的任务（.sql 导入
//   等）现在 acquire/release 配平，进度走保活通知；
// - 认库段释放只减计数，外层页面还持有时服务不停。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/actress_sql_import.dart';
import 'package:fqapp/actress/actress_sql_import_controller.dart';
import 'package:fqapp/actress/import_job_service.dart';

class CountingBridge extends ImportForegroundBridge {
  var starts = 0;
  var updates = 0;
  var stops = 0;
  String? lastStopText;
  bool? lastStopSuccess;

  @override
  Future<void> start(String text, {String? title}) async => starts++;

  @override
  Future<void> update(String text, double fraction) async => updates++;

  @override
  Future<void> stop({
    required bool success,
    required String text,
    String? resultOk,
    String? resultFail,
  }) async {
    stops++;
    lastStopText = text;
    lastStopSuccess = success;
  }
}

class FakeSqlImporter extends ActressSqlImporter {
  @override
  Future<ActressSqlImportResult> importFile({
    required String sqlPath,
    required String dbPath,
    required Future<void> Function() closeDatabase,
    required void Function(ActressSqlImportProgress progress) onProgress,
    bool Function()? isCancelled,
  }) async {
    onProgress(
      const ActressSqlImportProgress(
        phase: '正在导入',
        statements: 10,
        bytesRead: 50,
        totalBytes: 100,
      ),
    );
    return const ActressSqlImportResult(
      ok: true,
      videos: 3,
      actresses: 1,
      playUrls: 3,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('引用计数：分段持有段间不停服务，最后释放才 stop', () async {
    final bridge = CountingBridge();
    final keepAlive = ImportKeepAlive(bridge);

    // 页面拷贝段持有。
    await keepAlive.acquire('正在读取所选数据库文件');
    expect(bridge.starts, 1);
    expect(keepAlive.holders, 1);

    // 认库段、导入段先后持有/释放：服务全程不停。
    await keepAlive.acquire('正在识别数据库文件');
    await keepAlive.release(success: true, text: '识别完成');
    expect(bridge.stops, 0);
    await keepAlive.acquire('正在导入数据库');
    await keepAlive.release(success: true, text: '数据库导入完成');
    expect(bridge.stops, 0);
    expect(bridge.starts, 1, reason: '后续持有者不重复 start');
    expect(keepAlive.held, isTrue);

    // 页面段最后释放：这才真正 stop 并报终局。
    await keepAlive.release(success: true, text: '数据库导入完成');
    expect(bridge.stops, 1);
    expect(bridge.lastStopSuccess, isTrue);
    expect(keepAlive.holders, 0);
  });

  test('并发任务：一个先收尾不停服务，另一个继续保活', () async {
    final bridge = CountingBridge();
    final keepAlive = ImportKeepAlive(bridge);
    await keepAlive.acquire('导入');
    await keepAlive.acquire('爬取');
    await keepAlive.release(success: true, text: '爬取完成');
    expect(bridge.stops, 0);
    await keepAlive.release(success: false, text: '数据库导入失败');
    expect(bridge.stops, 1);
    expect(bridge.lastStopSuccess, isFalse);
  });

  test('任务控制器 .sql 导入持有保活且配平释放', () async {
    final dir = Directory.systemTemp.createTempSync('keepalive_ctrl_');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    final sql = File('${dir.path}/in.sql')..writeAsStringSync('-- x');
    final bridge = CountingBridge();
    final controller = ActressDbTaskController()
      ..keepAlive = ImportKeepAlive(bridge)
      ..importerFactory = (() => FakeSqlImporter())
      ..saveMeta = ((_) async {});
    // 磁力自动登记走真存储会碰库文件：指到不存在的库路径时
    // 登记失败被吞（控制器口径），不影响保活断言。

    final result = await controller.startSqlImport(
      sqlPath: sql.path,
      dbPath: '${dir.path}/work.db',
      closeDatabase: () async {},
    );
    // 让 unawaited 的 acquire/release 落定。
    await Future<void>.delayed(Duration.zero);

    expect(result?.ok, isTrue);
    expect(bridge.starts, 1);
    expect(bridge.updates, greaterThan(0), reason: '进度走保活通知');
    expect(bridge.stops, 1);
    expect(bridge.lastStopText, '数据库导入完成');
    expect(controller.keepAlive.holders, 0);
  });
}
