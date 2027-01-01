import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/builtin_native_book_sources.dart';
import 'package:fqapp/services/local_file_import.dart';
import 'package:fqapp/services/native_book_source.dart';

void main() {
  test('内置 native 书源 58 源自动分流小说漫画听书', () {
    final sources = builtinNativeBookSources();
    expect(sources.length, builtinNativeBookCount);
    expect(sources.length, 58);
    final counts = <String, int>{};
    for (final source in sources) {
      expect(isNativeBookSource(source), isTrue, reason: '${source['name']}');
      counts.update(
        nativeBookContentTypeKey(source),
        (v) => v + 1,
        ifAbsent: () => 1,
      );
    }
    expect(counts, {'audio': 12, 'comic': 25, 'novel': 21});
    expect(sources.any((s) => '${s['name']}'.contains('音乐在线')), isFalse);
    expect(
      sources.where(nativeBookIsAdult).length,
      17,
      reason: '18+ 组打 isAdult 认门控',
    );
  });

  test('native JSON 导入嗅探走书源路', () {
    expect(
      sniffJsonKind([
        {
          'sourceFormat': 'native',
          'name': 'x',
          'url': 'https://a',
          'type': 'comic',
        },
      ]),
      LocalJsonKind.legado,
    );
  });

  test('驱动带宿主 API 与五段入口', () {
    final source = builtinNativeBookSources().first;
    final driver = buildNativeBookDriverScript(raw: source, op: 'menus');
    expect(driver, contains('var http ='));
    expect(driver, contains('vars.get'));
    expect(driver, contains('stageExplore'));
  });
}
