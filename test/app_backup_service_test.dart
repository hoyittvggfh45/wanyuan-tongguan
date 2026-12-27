import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/services/app_backup_service.dart';

void main() {
  late Directory root;
  late Directory support;
  late Directory docs;
  late Box<dynamic> shelf;
  late Box<dynamic> history;
  var reloads = 0;

  AppBackupService service() => AppBackupService(
    supportDir: () async => support,
    docsDir: () async => docs,
    hiveBoxes: () async => {'shelf': shelf, 'history': history},
    onRestoredReload: () async => reloads++,
    publicRoot: () async => p.join(root.path, 'public'),
  );

  Future<File> seedFile(String base, String rel, Object content) async {
    final file = File(p.join(base, rel));
    await file.parent.create(recursive: true);
    if (content is List<int>) {
      await file.writeAsBytes(content, flush: true);
    } else {
      await file.writeAsString('$content', flush: true);
    }
    return file;
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('app_backup_test_');
    support = Directory(p.join(root.path, 'support'));
    docs = Directory(p.join(root.path, 'docs'));
    await support.create(recursive: true);
    await docs.create(recursive: true);
    Hive.init(p.join(root.path, 'hive'));
    shelf = await Hive.openBox<dynamic>('shelf');
    history = await Hive.openBox<dynamic>('history');
    reloads = 0;
    SharedPreferences.setMockInitialValues({});
  });

  tearDown(() async {
    await Hive.close();
    if (await root.exists()) await root.delete(recursive: true);
  });

  test('敏感键判定：鉴权/凭证进黑名单，正常设置不误伤', () {
    for (final key in [
      'tg_auth_credential_v1',
      'tg_auth_tg_id_v1',
      'cloud_cred_115',
      'cloud_drive_obfs_key_v1',
      'moyi_tmdb_api_key',
      'hongguo_account_session_v1',
      'some_token_v1',
    ]) {
      expect(AppBackupService.isSensitivePrefsKey(key), isTrue, reason: key);
    }
    for (final key in [
      'juhe_custom_sources',
      'fxp_market_installed_v1',
      'author_filter_enabled',
      'player_rate',
    ]) {
      expect(AppBackupService.isSensitivePrefsKey(key), isFalse, reason: key);
    }
  });

  test('备份→改动→恢复往返：插件/站点/历史/收藏/设置回来，鉴权不被覆盖', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'juhe_custom_sources',
      jsonEncode([
        {'id': 'a', 'address': '${support.path}/imported_py/a.py'},
      ]),
    );
    await prefs.setString('fxp_market_installed_v1', '{"plug.a":"1.0"}');
    await prefs.setBool('player_autoplay', true);
    await prefs.setString('tg_auth_credential_v1', 'OLD-CRED');
    await prefs.setString('tg_auth_tg_id_v1', '111');
    await prefs.setString('cloud_cred_115', 'PAN-SECRET');

    await seedFile(support.path, 'imported_py/a.py', 'print(1)');
    await seedFile(support.path, 'fxp_plugins/plug.a/jars/x.jar', [1, 2, 3]);
    await seedFile(
      support.path,
      'site_modules/sites/s.json',
      '{"path":"${support.path}/imported_py/a.py"}',
    );
    await seedFile(support.path, 'site_library/plugin_site_library.sql.gz', [
      9,
      9,
    ]);
    await seedFile(support.path, 'site_library/code/hash/a.py', 'cache');
    await seedFile(docs.path, 'idj_plugins/plug/bundle.json', '{"id":"plug"}');
    await seedFile(docs.path, 'haikuo/programs.json', '{"programs":[]}');
    await shelf.put('book:1', {'title': '收藏一'});
    await history.put('book:1', {'position': 42});

    final backup = await service().createBackup();
    expect(backup.file.path, contains('/Download/'));
    expect(await backup.file.exists(), isTrue);
    expect(backup.files, 6, reason: 'code 缓存不进包');

    // 备份包里不许有鉴权/凭证原文。
    final archive = ZipDecoder().decodeBytes(await backup.file.readAsBytes());
    final prefsText = utf8.decode(archive.findFile('prefs.json')!.content);
    expect(prefsText, isNot(contains('OLD-CRED')));
    expect(prefsText, isNot(contains('PAN-SECRET')));
    expect(prefsText, isNot(contains('tg_auth_')));
    expect(prefsText, contains('fxp_market_installed_v1'));
    // 本机绝对路径已占位符化，换机也能对上。
    expect(prefsText, isNot(contains(support.path)));

    final manifest = await service().readManifest(backup.file);
    expect(manifest.files, 6);
    expect(manifest.hiveRecords, 2);

    // 模拟重装后改动：插件没了、设置变了、收藏清空，
    // 且本机已重新绑定了新鉴权。
    await File(p.join(support.path, 'imported_py/a.py')).delete();
    await Directory(
      p.join(support.path, 'fxp_plugins'),
    ).delete(recursive: true);
    await prefs.setString('juhe_custom_sources', '[]');
    await prefs.setBool('player_autoplay', false);
    await prefs.setString('tg_auth_credential_v1', 'NEW-CRED');
    await prefs.setString('tg_auth_tg_id_v1', '222');
    await shelf.clear();
    await history.clear();

    final restored = await service().restoreBackup(backup.file);
    expect(restored.files, 6);
    expect(reloads, 1, reason: '恢复后各存储重载');

    expect(
      await File(p.join(support.path, 'imported_py/a.py')).readAsString(),
      'print(1)',
    );
    expect(
      await File(
        p.join(support.path, 'fxp_plugins/plug.a/jars/x.jar'),
      ).readAsBytes(),
      [1, 2, 3],
    );
    expect(
      await File(p.join(docs.path, 'idj_plugins/plug/bundle.json')).exists(),
      isTrue,
    );
    expect(
      await File(
        p.join(support.path, 'site_modules/sites/s.json'),
      ).readAsString(),
      contains('${support.path}/imported_py/a.py'),
    );
    final sources = jsonDecode(prefs.getString('juhe_custom_sources')!);
    expect(sources[0]['address'], '${support.path}/imported_py/a.py');
    expect(prefs.getString('fxp_market_installed_v1'), '{"plug.a":"1.0"}');
    expect(prefs.getBool('player_autoplay'), isTrue);
    expect(shelf.get('book:1'), {'title': '收藏一'});
    expect(history.get('book:1'), {'position': 42});

    // 鉴权红线：本机新绑定原样保留，备份里的旧凭证没回来。
    expect(prefs.getString('tg_auth_credential_v1'), 'NEW-CRED');
    expect(prefs.getString('tg_auth_tg_id_v1'), '222');
  });

  test('备份包被塞进鉴权键，恢复也跳过不覆盖', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('tg_auth_credential_v1', 'KEEP-ME');
    final evil = Archive()
      ..addFile(
        ArchiveFile(
          'manifest.json',
          0,
          utf8.encode(
            jsonEncode({
              'format': AppBackupService.format,
              'version': AppBackupService.version,
              'createdAt': 1,
              'prefsKeys': 1,
              'hiveRecords': 0,
              'files': 0,
            }),
          ),
        ),
      )
      ..addFile(
        ArchiveFile(
          'prefs.json',
          0,
          utf8.encode(
            jsonEncode({
              'tg_auth_credential_v1': {'t': 's', 'v': 'EVIL'},
              'player_autoplay': {'t': 'b', 'v': true},
            }),
          ),
        ),
      );
    // ArchiveFile 长度参数会被编码器按内容重算，这里传真实长度更稳。
    for (final file in evil.files) {
      file.size = file.content.length;
    }
    final zipFile = File(p.join(root.path, 'evil.zip'));
    await zipFile.writeAsBytes(ZipEncoder().encode(evil));

    await service().restoreBackup(zipFile);
    expect(prefs.getString('tg_auth_credential_v1'), 'KEEP-ME');
    expect(prefs.getBool('player_autoplay'), isTrue);
  });

  test('大文件往返不卡主线程路径，站点库 sqlite 本体不入包', () async {
    await seedFile(
      support.path,
      'fxp_plugins/big/jars/big.jar',
      List<int>.generate(4 * 1024 * 1024, (i) => i % 251),
    );
    await seedFile(support.path, 'site_library/site_library.db', [1, 2, 3]);
    await seedFile(support.path, 'site_library/site_library.db-wal', [4]);
    await seedFile(support.path, 'site_library/plugin_site_library.sql.gz', [
      9,
    ]);
    final backup = await service().createBackup();
    expect(backup.files, 2, reason: 'db/wal 可重建不入包，jar+sql.gz 入包');
    await Directory(
      p.join(support.path, 'fxp_plugins'),
    ).delete(recursive: true);
    final restored = await service().restoreBackup(backup.file);
    expect(restored.files, 2);
    expect(
      await File(
        p.join(support.path, 'fxp_plugins/big/jars/big.jar'),
      ).length(),
      4 * 1024 * 1024,
    );
  });

  test('恢复原子顶替在用文件且不留临时件，清单异常大明示拒绝', () async {
    await seedFile(support.path, 'fxp_plugins/plug/jars/x.jar', [7, 7, 7]);
    final backup = await service().createBackup();
    // 模拟恢复时目标 jar 还在（正被加载）：内容不同也要顶替成功。
    await seedFile(support.path, 'fxp_plugins/plug/jars/x.jar', [1]);
    final restored = await service().restoreBackup(backup.file);
    expect(restored.files, 1);
    expect(
      await File(p.join(support.path, 'fxp_plugins/plug/jars/x.jar'))
          .readAsBytes(),
      [7, 7, 7],
    );
    final leftovers = await Directory(support.path)
        .list(recursive: true)
        .where((e) => e.path.endsWith('.restore-tmp'))
        .length;
    expect(leftovers, 0);

    // 清单撑爆上限的包明示拒绝，不整份解进内存。
    final big = Archive()
      ..addFile(
        ArchiveFile(
          'manifest.json',
          0,
          utf8.encode(
            jsonEncode({
              'format': AppBackupService.format,
              'version': AppBackupService.version,
              'pad': 'x' * (2 * 1024 * 1024),
            }),
          ),
        ),
      );
    for (final file in big.files) {
      file.size = file.content.length;
    }
    final zipFile = File(p.join(root.path, 'big-manifest.zip'));
    await zipFile.writeAsBytes(ZipEncoder().encode(big));
    expect(
      () => service().readManifest(zipFile),
      throwsA(isA<FormatException>()),
    );
  });

  test('不是本格式的 zip 直接拒绝', () async {
    final zipFile = File(p.join(root.path, 'other.zip'));
    final archive = Archive()
      ..addFile(ArchiveFile('a.txt', 2, utf8.encode('hi')));
    await zipFile.writeAsBytes(ZipEncoder().encode(archive));
    expect(
      () => service().readManifest(zipFile),
      throwsA(isA<FormatException>()),
    );
  });
}
