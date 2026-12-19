import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/services/quality_memory.dart';

void main() {
  setUp(QualityMemory.clearForTesting);
  tearDown(QualityMemory.clearForTesting);

  test('remembers a quality name per series key', () {
    expect(QualityMemory.nameFor('a'), isNull);
    QualityMemory.remember('a', '360P');
    expect(QualityMemory.nameFor('a'), '360P');
    expect(QualityMemory.nameFor('b'), isNull);
  });

  test('a later choice overwrites the earlier one', () {
    QualityMemory.remember('a', '360P');
    QualityMemory.remember('a', '720P');
    expect(QualityMemory.nameFor('a'), '720P');
  });

  test('height persists across restart (load from disk)', () async {
    SharedPreferences.setMockInitialValues({});
    QualityMemory.remember('a', '高清', height: 720);
    // 等落盘完成再模拟重启：清内存、重读盘。
    await Future<void>.delayed(const Duration(milliseconds: 50));
    QualityMemory.clearForTesting();
    expect(QualityMemory.nameFor('a'), isNull);
    await QualityMemory.load();
    expect(QualityMemory.nameFor('a'), '高清');
    expect(QualityMemory.heightFor('a'), 720);
  });

  test('legacy name-only records migrate to height', () async {
    SharedPreferences.setMockInitialValues({
      'quality_height_v1': jsonEncode({'a': '720P', 'b': 1080}),
    });
    await QualityMemory.load();
    expect(QualityMemory.nameFor('a'), '720P');
    expect(QualityMemory.heightFor('a'), 720);
    expect(QualityMemory.heightFor('b'), 1080);
  });

  test('remember before load does not wipe other series on disk', () async {
    SharedPreferences.setMockInitialValues({
      'quality_height_v1': jsonEncode({
        'old': {'name': '360P', 'height': 360},
      }),
    });
    QualityMemory.remember('new', '1080P', height: 1080);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    QualityMemory.clearForTesting();
    await QualityMemory.load();
    expect(QualityMemory.heightFor('old'), 360);
    expect(QualityMemory.heightFor('new'), 1080);
  });

  test('clear drops every remembered choice', () {
    QualityMemory.remember('a', '360P');
    QualityMemory.clearForTesting();
    expect(QualityMemory.nameFor('a'), isNull);
  });
}
