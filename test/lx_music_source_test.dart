import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/local_file_import.dart';
import 'package:fqapp/services/lx_music_source.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// ikun 音源脚本头（2026-12-23 用户上传实文件头 + 质量声明）。
const _ikunHead = '''
/*!
 * @name ikun音源[冬至限定]
 * @description End: 2026-12-23 00:00
 * @version v5
 * @author ikunshare
 */
const API_URL = "https://c.wwwweb.top";
const MUSIC_QUALITY = {"kg":["128k","320k","flac"],"kw":["128k","320k","flac","flac24bit","hires"],"tx":["128k"],"wy":["128k","flac"]};
''';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    temp = await Directory.systemTemp.createTemp('lx_source_');
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'getApplicationSupportDirectory') {
            return temp.path;
          }
          return null;
        });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  test('LX 音源识别与解析：ikun 头命中，普通 JS 蜘蛛不命中', () {
    expect(looksLikeLxMusicSource(_ikunHead), isTrue);
    expect(
      looksLikeLxMusicSource('function homeContent() { return {}; }'),
      isFalse,
    );
    final info = parseLxMusicSource(_ikunHead, fileName: 'ikun.js');
    expect(info.name, 'ikun音源[冬至限定]');
    expect(info.version, 'v5');
    expect(info.author, 'ikunshare');
    expect(info.sources, ['kg', 'kw', 'tx', 'wy']);
    expect(info.qualities['kw'], contains('flac24bit'));
    // 分流：.js 的 LX 脚本走音源仓，不再误登记 JS 蜘蛛站。
    expect(
      classifyLocalImportFile('ikun-music-source.js', _ikunHead),
      LocalImportKind.lxMusicSource,
    );
    expect(
      classifyLocalImportFile('site.js', 'function homeContent() {}'),
      LocalImportKind.js,
    );
  });

  test('LX 音源落盘与批量导入汇总', () async {
    final store = LxMusicSourceStore(
      rootOverride: Directory('${temp.path}/lx'),
    );
    final info = await store.install(_ikunHead, fileName: 'ikun.js');
    expect(await File(info.path).exists(), isTrue);
    expect((await store.installed()).single.name, info.name);

    final batch = await LocalFileImportService.instance.importPickedFiles([
      (name: 'ikun-music-source.js', bytes: utf8.encode(_ikunHead), error: null),
    ]);
    expect(batch.successCount, 1);
    expect(batch.summaryText, contains('ikun音源[冬至限定]'));
    expect(batch.summaryText, contains('洛雪音源（kg/kw/tx/wy）'));
    final landed = await LxMusicSourceStore.instance.installed();
    expect(landed.map((e) => e.name), contains(info.name));
  });
}
