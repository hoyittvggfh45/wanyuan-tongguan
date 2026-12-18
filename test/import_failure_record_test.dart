// 最近一次失败记录（2026-11-29 失败可见化批）：存/读/清 +
// 原因清洗口径。用户真机拿不到日志文件，失败原因改落这里、
// 管理页直接展示——清洗必须保证英文异常原文绝不透出。
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/import_failure_record.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('ImportFailureStore 存取', () {
    test('记录后读得回，范围/原因/时间齐全', () async {
      await ImportFailureStore.record(
        scopeZh: ImportFailureStore.scopeBundledLoad,
        reasonZh: '装载验数不过：导入报 639 站、实读 0 站',
      );
      final record = await ImportFailureStore.read();
      expect(record, isNotNull);
      expect(record!.scopeZh, '内置站点装载');
      expect(record.reasonZh, contains('验数不过'));
      expect(record.atMs, greaterThan(0));
    });

    test('写入时即清洗：英文异常原文不落盘', () async {
      await ImportFailureStore.record(
        scopeZh: ImportFailureStore.scopeImport,
        reasonZh: 'FileSystemException: Cannot rename file, path = /x',
      );
      final record = await ImportFailureStore.read();
      expect(record!.reasonZh, isNot(contains('FileSystemException')));
      expect(record.reasonZh, contains('文件读写失败'));
    });

    test('clear 后读不到；clearIfScope 只清同范围', () async {
      await ImportFailureStore.record(
        scopeZh: ImportFailureStore.scopeImport,
        reasonZh: '文件内容有损坏',
      );
      await ImportFailureStore.clearIfScope(
        ImportFailureStore.scopeBundledLoad,
      );
      expect(await ImportFailureStore.read(), isNotNull);
      await ImportFailureStore.clearIfScope(ImportFailureStore.scopeImport);
      expect(await ImportFailureStore.read(), isNull);
      await ImportFailureStore.record(
        scopeZh: ImportFailureStore.scopeImport,
        reasonZh: '文件内容有损坏',
      );
      await ImportFailureStore.clear();
      expect(await ImportFailureStore.read(), isNull);
    });

    test('用户清除后同一次失败重复触发不重记，新原因照常记', () async {
      await ImportFailureStore.record(
        scopeZh: ImportFailureStore.scopeBundledLoad,
        reasonZh: '站点库结构不完整：缺表或缺列',
      );
      await ImportFailureStore.clear();
      expect(await ImportFailureStore.read(), isNull);
      // 冷启装载重跑同一次失败：不许生成新时间戳记录。
      await ImportFailureStore.record(
        scopeZh: ImportFailureStore.scopeBundledLoad,
        reasonZh: '站点库结构不完整：缺表或缺列',
      );
      expect(await ImportFailureStore.read(), isNull);
      // 原因变了是新失败：照常可见。
      await ImportFailureStore.record(
        scopeZh: ImportFailureStore.scopeBundledLoad,
        reasonZh: '站点库签名不对，已拒绝',
      );
      final record = await ImportFailureStore.read();
      expect(record, isNotNull);
      expect(record!.reasonZh, contains('签名不对'));
    });

    test('成功清记录后同原因再失败重新可见', () async {
      await ImportFailureStore.record(
        scopeZh: ImportFailureStore.scopeBundledLoad,
        reasonZh: '站点库结构不完整：缺表或缺列',
      );
      await ImportFailureStore.clear();
      await ImportFailureStore.clearIfScope(
        ImportFailureStore.scopeBundledLoad,
      );
      await ImportFailureStore.record(
        scopeZh: ImportFailureStore.scopeBundledLoad,
        reasonZh: '站点库结构不完整：缺表或缺列',
      );
      expect(await ImportFailureStore.read(), isNotNull);
    });

    test('没记录时读回 null', () async {
      expect(await ImportFailureStore.read(), isNull);
    });
  });

  group('sanitizeImportFailureReason 清洗口径', () {
    test('中文定版文案原样保留', () {
      expect(
        sanitizeImportFailureReason('不是站点库（format 不对）'),
        '不是站点库（format 不对）',
      );
    });

    test('StateError / Bad state 前缀剥掉、正文中文保留', () {
      expect(
        sanitizeImportFailureReason('StateError: 站点库缺清单行（manifest）'),
        '站点库缺清单行（manifest）',
      );
      expect(sanitizeImportFailureReason('Bad state: 详情为空'), '详情为空');
    });

    test('FormatException 换编码类中文说法', () {
      final out = sanitizeImportFailureReason(
        'FormatException: Unexpected extension byte (at offset 42)',
      );
      expect(out, contains('编码不对'));
      expect(out, isNot(contains('FormatException')));
    });

    test('FileSystemException 换存储类中文说法', () {
      final out = sanitizeImportFailureReason(
        'FileSystemException: No space left on device, path = /data/x',
      );
      expect(out, contains('文件读写失败'));
    });

    test('SqliteException 换库损坏类中文说法', () {
      final out = sanitizeImportFailureReason(
        'SqliteException(14): unable to open database file',
      );
      expect(out, contains('已损坏'));
      expect(out, isNot(contains('SqliteException')));
    });

    test('纯英文整句换总括中文，绝不透原文', () {
      final out = sanitizeImportFailureReason('something went terribly wrong');
      expect(out, '导入失败，现有数据库没有改动');
    });

    test('空串给总括句', () {
      expect(sanitizeImportFailureReason(''), '导入失败，现有数据库没有改动');
      expect(sanitizeImportFailureReason('  \n '), '导入失败，现有数据库没有改动');
    });

    test('多行只取首行', () {
      expect(
        sanitizeImportFailureReason('第一行中文原因\nsecond line english'),
        '第一行中文原因',
      );
    });
  });
}
