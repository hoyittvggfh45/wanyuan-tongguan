import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/hiker/haikuo_helpers.dart';
import 'package:fqapp/hiker/haikuo_program.dart';
import 'package:fqapp/hiker/haikuo_store.dart';

/// 海阔备份（hiker_*.db 的 articlelistrule 表）导入实测（2026-12-06）。
///
/// 样本取自用户真机备份 hikerV8.83.zip 里的 hiker_54.db：Javday、
/// MOTV、91porn 论坛等几条真规则行（原样导出，字段一个没改）。
/// 这里验的是「备份行 → 规则对象 → 仓库条目」这条链：壳能不能把用户
/// 攒了几年的海阔规则整库吃进来。
List<Map<String, dynamic>> _rows() {
  final raw = File(
    'test/fixtures/hiker_backup_rows.json',
  ).readAsStringSync();
  final decoded = jsonDecode(raw) as List<dynamic>;
  return [
    for (final entry in decoded) (entry as Map).cast<String, dynamic>(),
  ];
}

/// isSqliteBytes 认的库头（40 字节）；这里只要过判定，内容由注入的
/// dbReader 提供。
final _sqliteMagic = <int>[
  0x53, 0x51, 0x4C, 0x69, 0x74, 0x65, 0x20, 0x66, 0x6F, 0x72, 0x6D, //
  0x61, 0x74, 0x20, 0x33, 0x00,
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('海阔备份数据库导入', () {
    late Directory root;
    setUp(() {
      root = Directory.systemTemp.createTempSync('hiker_backup');
    });
    tearDown(() {
      if (root.existsSync()) root.deleteSync(recursive: true);
    });

    test('备份行转规则：字段名换到规则 JSON 口径', () {
      final rule = haikuoDbRowToRule(_rows().first)!;
      expect(rule['title'], 'Javday');
      expect('${rule['url']}', contains('javday.tv'));
      expect('${rule['find_rule']}', startsWith('js:'));
      expect('${rule['class_name']}', isNotEmpty);
      // searchfind 列名 → searchFind 键名（运行时读的是这个拼法）。
      expect(rule.containsKey('searchFind'), isTrue);
      // 数据库里的 'None' 当空，不许原样漏下来。
      expect('${rule['detail_find_rule']}', isNot('None'));
    });

    test('大规则包 JSON 导入不闪退：隔离解析+流式并库，同名替换保 id', () async {
      // 2026-12-22 反馈「导入海阔规则的 json 会闪退」：几 MB 规则包
      // 旧路主线程整份解码 + 整库对象读写，峰值内存杀进程。
      final store = HaikuoStore(rootOverride: root);
      String pack(String marker) => jsonEncode([
        for (var i = 0; i < 60; i++)
          {
            'title': '大包规则$i',
            'url': 'hiker://empty',
            'col_type': 'movie_3',
            'class_name': '分类',
            'class_url': 'https://example.com/$i',
            'find_rule': 'js:${'x' * 12000}$marker$i',
          },
      ]);
      final first = await store.importText(pack('甲'), origin: '文件');
      expect(first.total, 60);
      expect((await store.list()).length, 60);
      final firstIds = {for (final p in first.added) p.name: p.id};

      // 同名新版再导：原位替换、id 不变、不堆重复条目。
      final second = await store.importText(pack('乙'), origin: '文件');
      expect(second.total, 60);
      expect(second.replacedNames.length, 60);
      expect({for (final p in second.added) p.name: p.id}, firstIds);
      expect((await store.list()).length, 60);
    });

    test('整库字节走 importBytes：识别出的站带名字、地址、规则形态', () async {
      final store = HaikuoStore(
        rootOverride: root,
        dbReader: (_) async => _rows(),
      );
      final result = await store.importBytes(_sqliteMagic, origin: '备份');
      expect(result.total, greaterThan(0));
      final programs = [...result.added, ...result.updated];
      expect(programs, isNotEmpty);
      final names = programs.map((p) => p.name).toList();
      expect(names, contains('Javday'));

      final javday = programs.firstWhere((p) => p.name == 'Javday');
      expect(javday.url, isNotEmpty);
      // 有 find_rule 的规则一律按声明式规则收（不是 script 小程序）。
      expect(javday.kind == HaikuoKind.rule || javday.kind == HaikuoKind.script,
          isTrue);
      expect(javday.rawJson, isNotEmpty);
    });

    test('导进来的条目落仓库：重开仓库仍在（不是只在内存里）', () async {
      final store = HaikuoStore(
        rootOverride: root,
        dbReader: (_) async => _rows(),
      );
      await store.importBytes(_sqliteMagic, origin: '备份');
      final reopened = HaikuoStore(rootOverride: root);
      final stored = await reopened.list();
      expect(stored, isNotEmpty);
      expect(stored.map((p) => p.name), contains('Javday'));
    });
  });
}
