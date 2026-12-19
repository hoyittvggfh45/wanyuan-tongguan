// 批7 播放器增强单测：清晰度自动选 / 倍速 HUD 状态 / 剧场高度 /
// 音频输出分类（纯函数）+ 内嵌播放器快捷条与 HUD、剧场切换
// （组件）。组件只写一个用例走完全程（同 film_inline_autoplay
// 的挂死前科口径）。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/services/episode_source_cache.dart';
import 'package:fqapp/services/player_enhance.dart';
import 'package:fqapp/services/player_menu_preferences.dart';
import 'package:fqapp/services/quality_memory.dart';
import 'package:fqapp/widgets/series_detail/film_inline_player.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/controlled_player.dart';

EpisodeVariant _v(String name, String url, [int height = 0]) =>
    EpisodeVariant(name: name, url: url, keyHex: '', height: height);

void main() {
  group('清晰度自动选', () {
    final ladder = [
      _v('720P', 'https://x/720.mp4', 720),
      _v('1080P', 'https://x/1080.mp4', 1080),
      _v('360P', 'https://x/360.mp4', 360),
    ];

    test('完整阶梯没选过档自动上最高档（顺序无关）', () {
      final picked = resolveAutoVariant(
        ladder,
        currentUrl: 'https://x/720.mp4',
      );
      expect(picked?.name, '1080P');
    });

    test('已在最高档不切', () {
      expect(
        resolveAutoVariant(ladder, currentUrl: 'https://x/1080.mp4'),
        isNull,
      );
    });

    test('用户选过的档优先于最高档', () {
      final picked = resolveAutoVariant(
        ladder,
        currentUrl: 'https://x/1080.mp4',
        rememberedName: '360P',
      );
      expect(picked?.name, '360P');
    });

    test('主地址不在表里（备选兜底档）不自动降档', () {
      // 360P 公开直链只是兜底备选，主地址是正片，不许自动切过去。
      expect(
        resolveAutoVariant([
          _v('360P', 'https://x/360.mp4', 360),
        ], currentUrl: 'https://x/main.mp4'),
        isNull,
      );
    });

    test('线路档不是清晰度：不自动切、最高档为 null', () {
      final lines = [
        _v('线路1', 'https://x/1.mp4'),
        _v('线路2', 'https://x/2.mp4'),
      ];
      expect(highestQualityVariant(lines), isNull);
      expect(resolveAutoVariant(lines, currentUrl: 'https://x/1.mp4'), isNull);
    });

    test('4K/2K 名字认档，竖屏 height 长边不误排', () {
      expect(variantQualityScore(_v('4K', 'u')), 2160);
      expect(variantQualityScore(_v('2K', 'u')), 1440);
      // 竖屏 720P 的 height 是长边 1280，分数仍按名字算 720。
      expect(variantQualityScore(_v('720P', 'u', 1280)), 720);
      expect(variantQualityScore(_v('原画', 'u', 1080)), 1080);
      expect(variantQualityScore(_v('HEVC', 'u')), 0);
    });

    test('名字认不出按高度认领：同分精确、缺档退低不擅自升', () {
      // 跨集/跨站同档名字写法不同（高清 vs 720P）：名字落空，
      // 靠持久化高度分认领（上游 __quality_height_v1 口径）。
      final renamed = [
        _v('超清', 'https://x/hd.mp4', 1080),
        _v('高清', 'https://x/sd.mp4', 720),
        _v('流畅', 'https://x/low.mp4', 360),
      ];
      expect(
        resolveAutoVariant(
          renamed,
          currentUrl: 'https://x/hd.mp4',
          rememberedName: '720P',
          rememberedHeight: 720,
        )?.name,
        '高清',
      );
      // 记的是 720、本集只有 1080/480：退 480，不擅自上 1080。
      expect(
        resolveAutoVariant(
          [
            _v('1080P', 'https://x/1080.mp4', 1080),
            _v('480P', 'https://x/480.mp4', 480),
          ],
          currentUrl: 'https://x/1080.mp4',
          rememberedHeight: 720,
        )?.name,
        '480P',
      );
      // 全比记住的高：取最低档，不跳最高。
      expect(
        resolveAutoVariant(
          ladder,
          currentUrl: 'https://x/720.mp4',
          rememberedHeight: 240,
        )?.name,
        '360P',
      );
      // 线路档分数 0 不参与高度认领。
      expect(
        resolveAutoVariant(
          [_v('线路1', 'https://x/1.mp4'), _v('线路2', 'https://x/2.mp4')],
          currentUrl: 'https://x/1.mp4',
          rememberedHeight: 720,
        ),
        isNull,
      );
    });

    test('档位表高到低排、同分保原序、线路档垫底', () {
      final sorted = sortedVariantsByQuality([
        _v('线路1', 'https://x/l1.mp4'),
        _v('360P', 'https://x/360.mp4', 360),
        _v('1080P', 'https://x/1080.mp4', 1080),
        _v('720P', 'https://x/720.mp4', 720),
      ]);
      expect(sorted.map((v) => v.name), ['1080P', '720P', '360P', '线路1']);
    });
  });

  group('倍速 HUD 状态', () {
    test('档位循环与文案', () {
      expect(nextPlayerSpeed(1.0), 1.25);
      expect(nextPlayerSpeed(2.0), 0.5);
      expect(nextPlayerSpeed(0.5), 1.0);
      expect(nextPlayerSpeed(0.75), 1.25);
      expect(playerSpeedLabel(1.0), '1.0x');
      expect(playerSpeedLabel(1.25), '1.25x');
      expect(playerSpeedLabel(2.0), '2.0x');
    });

    test('亮起后到时自隐、连点续命', () {
      var hud = const SpeedHudState();
      expect(hud.isVisibleAt(0), isFalse);
      hud = hud.show(1.5, 1000);
      expect(hud.label, '1.5x');
      expect(hud.isVisibleAt(1000), isTrue);
      expect(hud.isVisibleAt(1000 + SpeedHudState.displayMs - 1), isTrue);
      expect(hud.isVisibleAt(1000 + SpeedHudState.displayMs), isFalse);
      hud = hud.show(2.0, 1500);
      expect(hud.label, '2.0x');
      expect(hud.isVisibleAt(1000 + SpeedHudState.displayMs), isTrue);
    });
  });

  group('剧场模式舞台高', () {
    test('竖屏普通 16:9、剧场放大到屏高 72%', () {
      expect(
        theaterStageHeight(screenWidth: 390, screenHeight: 844, theater: false),
        closeTo(390 * 9 / 16, 0.001),
      );
      expect(
        theaterStageHeight(screenWidth: 390, screenHeight: 844, theater: true),
        closeTo(844 * 0.72, 0.001),
      );
    });

    test('横屏普通限高 62%、剧场 90%', () {
      expect(
        theaterStageHeight(screenWidth: 844, screenHeight: 390, theater: false),
        closeTo(390 * 0.62, 0.001),
      );
      expect(
        theaterStageHeight(screenWidth: 844, screenHeight: 390, theater: true),
        closeTo(390 * 0.9, 0.001),
      );
    });

    test('剧场态恒不小于普通态', () {
      for (final (w, h) in [(390.0, 844.0), (844.0, 390.0), (300.0, 390.0)]) {
        expect(
          theaterStageHeight(screenWidth: w, screenHeight: h, theater: true),
          greaterThanOrEqualTo(
            theaterStageHeight(screenWidth: w, screenHeight: h, theater: false),
          ),
        );
      }
    });
  });

  group('音频输出分类', () {
    test('安卓设备类型归并', () {
      expect(classifyAudioDeviceType(2), AudioOutputKind.speaker);
      expect(classifyAudioDeviceType(8), AudioOutputKind.bluetooth);
      expect(classifyAudioDeviceType(26), AudioOutputKind.bluetooth);
      expect(classifyAudioDeviceType(3), AudioOutputKind.wired);
      expect(classifyAudioDeviceType(22), AudioOutputKind.wired);
      expect(classifyAudioDeviceType(1), AudioOutputKind.other);
    });

    test('可用输出去重排序', () {
      expect(summarizeAudioOutputs([8, 2, 8, 3]), [
        AudioOutputKind.speaker,
        AudioOutputKind.bluetooth,
        AudioOutputKind.wired,
      ]);
      expect(summarizeAudioOutputs(const []), isEmpty);
    });
  });

  group('内嵌播放器快捷条/HUD/剧场', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      QualityMemory.clearForTesting();
      PlayerMenuPreferences.resetForTest();
    });
    tearDown(() {
      QualityMemory.clearForTesting();
      PlayerMenuPreferences.resetForTest();
    });

    testWidgets('快捷条一排齐、倍速 HUD 亮隐、剧场切换放大', (tester) async {
      final players = <ControlledNativePlayer>[];
      final theaterEvents = <bool>[];
      final playerKey = GlobalKey<FilmInlinePlayerState>();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 800,
                child: FilmInlinePlayer(
                  key: playerKey,
                  seriesId: 'film',
                  title: '测试片',
                  coverUrl: '',
                  episodes: [
                    Chapter(itemId: 'film-1', title: '第1集', volumeName: '剧集'),
                  ],
                  episodeIndex: 0,
                  contentLoader: (itemId, tab) async => {
                    'video_url': 'https://example.invalid/$itemId.mp4',
                  },
                  playerFactory: () {
                    final player = ControlledNativePlayer();
                    players.add(player);
                    return player;
                  },
                  onFullscreen: () {},
                  onTheaterChanged: theaterEvents.add,
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.byKey(const ValueKey('film-inline-play')));
      for (var i = 0; i < 50 && players.isEmpty; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(players, hasLength(1));
      players.single.emitFirstFrame();
      await tester.pump();

      // 快捷条一排：倍速/清晰度/字幕/剧场/画中画都在场。
      for (final key in [
        'film-inline-speed',
        'film-inline-quality',
        'film-inline-subtitle',
        'film-inline-theater',
        'film-inline-pip',
        'film-inline-system-pip',
      ]) {
        expect(find.byKey(ValueKey(key)), findsOneWidget, reason: key);
      }
      final normalHeight = tester
          .getSize(find.byKey(const ValueKey('film-inline-player')))
          .height;

      // 点倍速：HUD 亮 1.25x，到时自隐。
      await tester.tap(find.byKey(const ValueKey('film-inline-speed')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(
        find.byKey(const ValueKey('film-inline-speed-hud')),
        findsOneWidget,
      );
      expect(find.text('1.25x'), findsWidgets);
      await tester.pump(
        const Duration(milliseconds: SpeedHudState.displayMs + 100),
      );
      expect(find.byKey(const ValueKey('film-inline-speed-hud')), findsNothing);

      // 点剧场：状态与回调都翻转、舞台变高；再点恢复。
      await tester.tap(find.byKey(const ValueKey('film-inline-theater')));
      await tester.pump();
      expect(playerKey.currentState!.theater, isTrue);
      expect(theaterEvents, [true]);
      final theaterHeight = tester
          .getSize(find.byKey(const ValueKey('film-inline-player')))
          .height;
      expect(theaterHeight, greaterThan(normalHeight));

      await tester.tap(find.byKey(const ValueKey('film-inline-theater')));
      await tester.pump();
      expect(playerKey.currentState!.theater, isFalse);
      expect(theaterEvents, [true, false]);
    });
  });
}
