import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/local_source_scan.dart';

void main() {
  test('本地源删除只删扫描目录内源文件', () {
    expect(isDeletableLocalSource('/storage/emulated/0/MYTV/a.py', ['/storage/emulated/0/MYTV']), isTrue);
    expect(isDeletableLocalSource('/storage/emulated/0/MYTV/sub/b.json', ['/storage/emulated/0/MYTV']), isTrue);
    expect(isDeletableLocalSource('/storage/emulated/0/MYTV/../secret.py', ['/storage/emulated/0/MYTV']), isFalse);
    expect(isDeletableLocalSource('/storage/emulated/0/Other/a.py', ['/storage/emulated/0/MYTV']), isFalse);
    expect(isDeletableLocalSource('/storage/emulated/0/MYTV/a.mp4', ['/storage/emulated/0/MYTV']), isFalse);
  });

  test('尾巴规则剥站名', () {
    expect(stripTailRules('51大赛终极完美', ['终极完美']), '51大赛');
    expect(stripTailRules('苹果视频-3', ['终极完美']), '苹果视频-3');
  });

  test('扫描与删除本地源文件', () async {
    final dir = await Directory.systemTemp.createTemp('srcdetect');
    addTearDown(() => dir.delete(recursive: true));
    await File('${dir.path}/a.py').writeAsString('x');
    await File('${dir.path}/b.mp4').writeAsString('x');
    final found = await scanLocalSources([dir.path]);
    expect(found.map((f) => f.name), ['a']);
    expect(await deleteLocalSource(found.single.path, [dir.path]), isTrue);
    expect(await File('${dir.path}/a.py').exists(), isFalse);
  });
}
