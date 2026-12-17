import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/cloud_drive/pan_scrape_settings.dart';
import 'package:fqapp/cloud_drive/pan_scrape_tg_notify.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  PanScrapeNotifyItem item(String key, {String title = '片'}) =>
      PanScrapeNotifyItem(
        itemKey: key,
        title: title,
        code: 'ABC-${key.hashCode.abs() % 900 + 100}',
        actresses: const ['女优甲'],
        panName: '115网盘',
      );

  test('攒批合并一批发，已报记账不重复', () async {
    final batches = <List<PanScrapeNotifyItem>>[];
    final notify = PanScrapeTgNotify(
      sender: (items) async {
        batches.add(items);
        return true;
      },
      window: const Duration(hours: 1),
    );
    await notify.offer(item('pan115|1'));
    await notify.offer(item('pan115|2'));
    await notify.offer(item('pan115|1')); // 攒批内重复丢
    expect(batches, isEmpty);
    await notify.flush();
    expect(batches.length, 1);
    expect(batches.single.length, 2);

    // 已报过的不再报。
    await notify.offer(item('pan115|1'));
    await notify.flush();
    expect(batches.length, 1);
  });

  test('攒满一批立即发', () async {
    final batches = <List<PanScrapeNotifyItem>>[];
    final notify = PanScrapeTgNotify(
      sender: (items) async {
        batches.add(items);
        return true;
      },
      window: const Duration(hours: 1),
      maxBatch: 2,
    );
    await notify.offer(item('a|1'));
    await notify.offer(item('a|2'));
    expect(batches.length, 1);
    expect(batches.single.length, 2);
  });

  test('D27 发送失败回队自动重试，不用等下次再报', () async {
    var ok = false;
    final batches = <List<PanScrapeNotifyItem>>[];
    final notify = PanScrapeTgNotify(
      sender: (items) async {
        batches.add(items);
        return ok;
      },
      window: const Duration(hours: 1),
      retryBaseDelay: const Duration(milliseconds: 10),
    );
    await notify.offer(item('a|1'));
    await notify.flush();
    expect(batches.length, 1);
    // 不再 offer：退避到点自动重发同一批。
    ok = true;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(batches.length, 2);
    expect(batches.last.single.itemKey, 'a|1');
    // 成功记账后不再报。
    await notify.offer(item('a|1'));
    await notify.flush();
    expect(batches.length, 2);
  });

  test('设置开关默认开，存档往返', () {
    expect(PanScrapeDefaults.settings.tgNotifyGroup, isTrue);
    final off = PanScrapeDefaults.settings.copyWith(tgNotifyGroup: false);
    final back = PanScrapeSettings.fromJson(
      off.toJson(),
      defaults: PanScrapeDefaults.settings,
    );
    expect(back.tgNotifyGroup, isFalse);
    // 老存档缺键按默认开。
    final legacy = PanScrapeSettings.fromJson(
      const {},
      defaults: PanScrapeDefaults.settings,
    );
    expect(legacy.tgNotifyGroup, isTrue);
  });

  test('网盘名显具体网盘', () {
    expect(panNotifyPanName('pan115'), '115网盘');
    expect(panNotifyPanName('pikpak'), 'PikPak网盘');
    expect(panNotifyPanName('unknown'), '网盘');
  });

  test('刮削与离线两路同番号合并一条，字段取全不重复', () async {
    final batches = <List<PanScrapeNotifyItem>>[];
    final notify = PanScrapeTgNotify(
      sender: (items) async {
        batches.add(items);
        return true;
      },
      window: const Duration(hours: 1),
    );
    // 离线成功先报（字段瘦），刮削后报补齐年份/标签/大小。
    await notify.offer(
      const PanScrapeNotifyItem(
        itemKey: 'mp:t1',
        title: '片',
        code: 'ABC-123',
        actresses: ['女优甲'],
        panName: '115网盘',
      ),
    );
    await notify.offer(
      const PanScrapeNotifyItem(
        itemKey: 'pan115|9',
        title: 'ABC-123 片名全',
        code: 'abc123',
        cover: 'https://example.com/c.jpg',
        panName: '115网盘',
        year: 2024,
        tags: ['巨乳'],
        durationMinutes: 120,
        versionSizes: [2000000000],
        subtitles: ['中字'],
      ),
    );
    await notify.flush();
    expect(batches.single.length, 1);
    final merged = batches.single.single;
    expect(merged.year, 2024);
    expect(merged.tags, ['巨乳']);
    expect(merged.versionSizes, [2000000000]);
    expect(merged.actresses, ['女优甲']);
    final json = merged.toJson();
    expect(json['year'], 2024);
    expect(json['sizes'], [2000000000]);
    expect(json['subtitles'], ['中字']);
    // 已报后另一路同番号不再报。
    await notify.offer(
      const PanScrapeNotifyItem(
        itemKey: 'pan115|10',
        title: '片',
        code: 'ABC-123',
      ),
    );
    await notify.flush();
    expect(batches.length, 1);
  });

  test('字幕标注与年份只认真值', () {
    expect(panNotifySubtitles('ABC-123 [中字].mp4'), ['中字']);
    expect(panNotifySubtitles('ABC-123 英文字幕 日字'), ['英字', '日字']);
    expect(panNotifySubtitles('ABC-123.mp4'), isEmpty);
    expect(panNotifyYear('2024-09-06'), 2024);
    expect(panNotifyYear(''), 0);
  });
}
