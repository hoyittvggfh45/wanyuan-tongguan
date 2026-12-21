import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/app_update.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 魔蚁同步批 B8 软件内更新：版本模型、选版、强制窗口、续传
/// 决策、「稍后再说」语义、桥兜底。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('AppVersion 解析与比较', () {
    test('从标签/发布名抠版本号，缺构建号按 0', () {
      expect(AppVersion.tryParse('v1.0.1104'), const AppVersion(1, 0, 1104, 0));
      expect(
        AppVersion.tryParse('huoyi-juhe-1.0.1104-arm64'),
        const AppVersion(1, 0, 1104, 0),
      );
      expect(AppVersion.tryParse('1.0.12+37'), const AppVersion(1, 0, 12, 37));
      expect(AppVersion.tryParse('1.0.12-37'), const AppVersion(1, 0, 12, 37));
      expect(AppVersion.tryParse('没有版本号'), isNull);
      expect(AppVersion.tryParse(null), isNull);
    });

    test('逐级比较，toString 不含构建号', () {
      expect(
        const AppVersion(1, 0, 12, 37) > const AppVersion(1, 0, 12, 36),
        isTrue,
      );
      expect(
        const AppVersion(1, 1, 0, 0) > const AppVersion(1, 0, 99, 99),
        isTrue,
      );
      expect(const AppVersion(1, 0, 12, 37).toString(), '1.0.12');
    });
  });

  group('selectAppRelease 选版', () {
    Map<String, dynamic> release(
      String tag, {
      bool draft = false,
      bool prerelease = false,
      String body = '',
      List<Map<String, dynamic>> assets = const [],
    }) => <String, dynamic>{
      'tag_name': tag,
      'name': tag,
      'draft': draft,
      'prerelease': prerelease,
      'body': body,
      'html_url': 'https://example.com/$tag',
      'assets': assets,
    };

    test('跳过草稿/预发布/core- 标签，取版本最大而非第一条', () {
      final picked = selectAppRelease(<dynamic>[
        release('v9.9.9', draft: true),
        release('v8.0.0', prerelease: true),
        release('core-v7.0.0'),
        release('v1.0.1104'),
        release('v1.0.1105'),
        release('v1.0.1103'),
        release('nightly'),
      ]);
      expect(picked?.tag, 'v1.0.1105');
    });

    test('APK 资产优先 arm64，校验和取 digest 的 sha256 后段', () {
      final picked = selectAppRelease(<dynamic>[
        release(
          'v2.0.0',
          assets: <Map<String, dynamic>>[
            <String, dynamic>{
              'name': 'app-armeabi-v7a.apk',
              'browser_download_url': 'https://example.com/v7a.apk',
              'size': 100,
              'digest': 'sha256:AAAA',
            },
            <String, dynamic>{
              'name': 'app-arm64-v8a.apk',
              'browser_download_url': 'https://example.com/v8a.apk',
              'size': 120,
              'digest': 'sha256:DEADBEEF',
            },
          ],
        ),
      ]);
      expect(picked?.apkName, 'app-arm64-v8a.apk');
      expect(picked?.apkUrl, 'https://example.com/v8a.apk');
      expect(picked?.apkSize, 120);
      expect(picked?.apkSha256, 'deadbeef');
    });

    test('混包资产不取第一个：测试/未签名包不作整包更新', () {
      final picked = selectAppRelease(<dynamic>[
        release(
          'v2026.12.149',
          assets: <Map<String, dynamic>>[
            <String, dynamic>{
              'name': 'hmys-test-v2026.12.149-arm64.apk',
              'browser_download_url': 'https://example.com/test.apk',
              'size': 90,
            },
            <String, dynamic>{
              'name': 'app-release-unsigned.apk',
              'browser_download_url': 'https://example.com/unsigned.apk',
              'size': 91,
            },
            <String, dynamic>{
              'name': 'hmfq-v2026.12.149-arm64.apk',
              'browser_download_url': 'https://example.com/official.apk',
              'size': 92,
            },
          ],
        ),
      ]);
      expect(picked?.apkName, 'hmfq-v2026.12.149-arm64.apk');
    });

    test('没有合格发布回 null', () {
      expect(selectAppRelease(<dynamic>[]), isNull);
      expect(selectAppRelease(<dynamic>[release('core-v1.0.0')]), isNull);
    });
  });

  group('强制更新窗口', () {
    AppReleaseInfo info(String notes) => AppReleaseInfo(
      version: const AppVersion(2, 0, 0),
      tag: 'v2.0.0',
      name: 'v2.0.0',
      notes: notes,
      htmlUrl: 'https://example.com',
    );

    test('无窗口不强制；窗口内强制；窗口外不强制', () {
      const current = AppVersion(1, 0, 0);
      final now = DateTime(2026, 11, 26, 12);
      expect(
        isForceUpdate(current: current, latest: info('普通说明'), now: now),
        isFalse,
      );
      expect(
        isForceUpdate(
          current: current,
          latest: info('说明\nFORCE_AFTER: 2026-11-20\nFORCE_UNTIL: 2026-11-30'),
          now: now,
        ),
        isTrue,
      );
      expect(
        isForceUpdate(
          current: current,
          latest: info('FORCE_AFTER: 2026-12-01'),
          now: now,
        ),
        isFalse,
      );
      expect(
        isForceUpdate(
          current: current,
          latest: info('FORCE_UNTIL: 2026-11-25'),
          now: now,
        ),
        isFalse,
      );
    });

    test('最新版不高于当前版永不强制；纯日期 UNTIL 按当天 23:59:59', () {
      final window = parseForceWindow('FORCE_UNTIL: 2026-11-30');
      expect(window.until, DateTime(2026, 11, 30, 23, 59, 59, 999));
      expect(
        isForceUpdate(
          current: const AppVersion(2, 0, 0),
          latest: info('FORCE_AFTER: 2026-01-01'),
          now: DateTime(2026, 11, 26),
        ),
        isFalse,
      );
    });
  });

  group('续传决策 resumeDecision', () {
    test('206+已有字节续写；200 重下；416 删掉报错', () {
      expect(
        resumeDecision(existingBytes: 100, statusCode: 206),
        ResumeAction.append,
      );
      expect(
        resumeDecision(existingBytes: 100, statusCode: 200),
        ResumeAction.restart,
      );
      expect(
        resumeDecision(existingBytes: 0, statusCode: 206),
        ResumeAction.restart,
      );
      expect(
        resumeDecision(existingBytes: 100, statusCode: 416),
        ResumeAction.discardAndFail,
      );
    });
  });

  group('「稍后再说」只跳本版', () {
    test('存版本字符串全等：同版跳过、更高版不跳', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final checker = AppUpdateChecker();
      await checker.dismiss(const AppVersion(1, 0, 12, 37));
      expect(await checker.isDismissed(const AppVersion(1, 0, 12, 99)), isTrue);
      expect(await checker.isDismissed(const AppVersion(1, 0, 13, 0)), isFalse);
    });
  });

  group('安卓桥兜底', () {
    test('桥缺失时 currentVersion 回 0.0.0、openUrl 回 false', () async {
      final bridge = AppUpdateBridge(
        const MethodChannel('fqapp/appupdate-test-missing'),
      );
      expect(await bridge.currentVersion(), const AppVersion(0, 0, 0, 0));
      expect(await bridge.openUrl('https://example.com'), isFalse);
    });

    test('appInfo 解析：versionName 抠版本、versionCode 作构建号', () async {
      const channel = MethodChannel('fqapp/appupdate-test');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'appInfo') {
              return <String, dynamic>{
                'versionName': '1.0.1104',
                'versionCode': 20261104,
              };
            }
            return null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      final bridge = AppUpdateBridge(channel);
      expect(
        await bridge.currentVersion(),
        const AppVersion(1, 0, 1104, 20261104),
      );
    });
  });

  group('公开整包清单兜底（只鉴权版，测试版私有）', () {
    Map<String, dynamic> manifest() => <String, dynamic>{
      'version': 1,
      'releases': <Map<String, dynamic>>[
        <String, dynamic>{
          'flavor': 'auth',
          'version': '2026.12.139',
          'versionCode': 202612139,
          'tag': 'v2026.12.139',
          'apkUrl': 'https://example.com/auth.apk',
          'apkName': 'auth.apk',
        },
        <String, dynamic>{
          'flavor': 'test',
          'version': '2026.12.138',
          'versionCode': 202612138,
          'tag': 'v2026.12.138',
          'apkUrl': 'https://example.com/test138.apk',
          'apkName': 'test138.apk',
        },
        <String, dynamic>{
          'flavor': 'test',
          'version': '2026.12.139',
          'versionCode': 202612139,
          'tag': 'v2026.12.139',
          'name': '鸿蒙影视 2026.12.139',
          'notes': '修复若干',
          'htmlUrl': 'https://example.com/test139',
          'apkUrl': 'https://example.com/test139.apk',
          'apkName': 'hmys-test-v2026.12.139-arm64.apk',
          'apkSize': 123,
          'apkSha256': 'ABCDEF',
          'publishedAt': '2026-12-16T00:00:00Z',
        },
      ],
    };

    test('只认本 flavor、取最大版、字段齐全', () {
      final test = parseAppUpdateManifest(manifest(), 'test');
      expect(test?.version, const AppVersion(2026, 12, 139, 202612139));
      expect(test?.apkName, 'hmys-test-v2026.12.139-arm64.apk');
      expect(test?.apkSha256, 'abcdef');
      expect(test?.hasApk, isTrue);
      expect(parseAppUpdateManifest(manifest(), 'auth')?.apkName, 'auth.apk');
      expect(parseAppUpdateManifest(<String, dynamic>{}, 'test'), isNull);
      expect(parseAppUpdateManifest(null, 'test'), isNull);
    });

    test('Releases API 404 时走清单兜底，鉴权版查得到新版', () async {
      // flutter test 默认 mock HttpClient 恒回 400，关掉走真 loopback。
      HttpOverrides.global = null;
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        if (request.uri.path == '/manifest.json') {
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode(manifest()));
        } else {
          request.response.statusCode = HttpStatus.notFound;
        }
        await request.response.close();
      });
      final base = 'http://${server.address.host}:${server.port}';
      final checker = AppUpdateChecker(
        releasesApiUrl: '$base/releases',
        manifestUrls: <String>['$base/missing.json', '$base/manifest.json'],
        flavor: 'auth',
      );
      final latest = await checker.fetchLatest();
      expect(latest?.version, const AppVersion(2026, 12, 139, 202612139));
      expect(await checker.cachedLatestVersion(), '2026.12.139');
    });

    test('两路都失败抛中文错、无 Bad state 英文外壳', () async {
      HttpOverrides.global = null;
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      });
      final base = 'http://${server.address.host}:${server.port}';
      final checker = AppUpdateChecker(
        releasesApiUrl: '$base/releases',
        manifestUrls: <String>['$base/manifest.json'],
        flavor: 'auth',
      );
      await expectLater(
        checker.fetchLatest(),
        throwsA(predicate<Object>((e) => appUpdateErrorText(e) == '更新源返回 404')),
      );
      expect(appUpdateErrorText(StateError('更新源返回 404')), '更新源返回 404');
    });

    test('测试版私有不走公开清单，整包私发明示', () async {
      HttpOverrides.global = null;
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var manifestHits = 0;
      server.listen((request) async {
        if (request.uri.path == '/manifest.json') {
          manifestHits++;
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode(manifest()));
        } else {
          request.response.statusCode = HttpStatus.notFound;
        }
        await request.response.close();
      });
      final base = 'http://${server.address.host}:${server.port}';
      final checker = AppUpdateChecker(
        releasesApiUrl: '$base/releases',
        manifestUrls: <String>['$base/manifest.json'],
        flavor: 'test',
      );
      await expectLater(
        checker.fetchLatest(),
        throwsA(
          predicate<Object>((e) => appUpdateErrorText(e).contains('测试版为私有版')),
        ),
      );
      expect(manifestHits, 0);
    });
  });

  test('整包更新仓按版分流，不再查旧仓 huoyi-juhe', () {
    // 单测无 HMYS_TEST define = 鉴权版口径。
    expect(kAppUpdateRepoSlug, 'hoyittvggfh45/wanyuan-tongguan');
    expect(appUpdateReleasesApiUrl, contains('wanyuan-tongguan'));
    expect(appUpdateReleasesPageUrl, contains('wanyuan-tongguan'));
    expect(kAppUpdateFlavor, 'auth');
    expect(
      kAppUpdateManifestUrls.first,
      contains('fanren-apk-plugins/main/app-update/manifest.json'),
    );
  });

  group('app 内更新（2026-12-19 用户令）', () {
    test('选版跳过 hotpatch- 热补丁 Release，不当整包', () {
      Map<String, dynamic> rel(String tag, String name) => <String, dynamic>{
        'tag_name': tag,
        'name': name,
        'draft': false,
        'prerelease': false,
        'body': '',
        'html_url': 'https://example.com/$tag',
        'assets': const <dynamic>[],
      };
      final picked = selectAppRelease(<dynamic>[
        rel('hotpatch-auth-202612150-1', '鸿蒙视界 2026.12.151 补丁'),
        rel('v2026.12.150', 'v2026.12.150'),
      ]);
      expect(picked?.tag, 'v2026.12.150');
    });

    test('下载候选：GitHub 直链后跟两路镜像，非 GitHub 只原链', () {
      const gh = AppReleaseInfo(
        version: AppVersion(2026, 12, 151),
        tag: 'v2026.12.151',
        name: 'v2026.12.151',
        notes: '',
        htmlUrl: 'https://example.com',
        apkUrl:
            'https://github.com/hoyittvggfh45/wanyuan-tongguan/releases/download/v2026.12.151/hmfq.apk',
        apkName: 'hmfq.apk',
      );
      final candidates = apkDownloadCandidates(gh);
      expect(candidates.length, 3);
      expect(candidates.first, gh.apkUrl);
      expect(
        candidates[1],
        startsWith('https://gh-proxy.com/https://github.com/'),
      );
      expect(
        candidates[2],
        startsWith('https://gh-proxy.playdreamer.cn/https://github.com/'),
      );
      const other = AppReleaseInfo(
        version: AppVersion(1, 0, 0),
        tag: 'v1.0.0',
        name: 'v1.0.0',
        notes: '',
        htmlUrl: 'https://example.com',
        apkUrl: 'https://example.com/a.apk',
        apkName: 'a.apk',
      );
      expect(apkDownloadCandidates(other), ['https://example.com/a.apk']);
    });

    test('API 与清单取版本高者：清单更新时不被 API 旧版压住', () async {
      HttpOverrides.global = null;
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        request.response.headers.contentType = ContentType.json;
        if (request.uri.path == '/manifest.json') {
          request.response.write(
            jsonEncode(<String, dynamic>{
              'version': 1,
              'releases': <Map<String, dynamic>>[
                <String, dynamic>{
                  'flavor': 'auth',
                  'version': '2026.12.151',
                  'versionCode': 202612151,
                  'tag': 'v2026.12.151',
                  'apkUrl': 'https://example.com/new.apk',
                  'apkName': 'new.apk',
                },
              ],
            }),
          );
        } else {
          request.response.write(
            jsonEncode(<Map<String, dynamic>>[
              <String, dynamic>{
                'tag_name': 'v2026.12.150',
                'name': 'v2026.12.150',
                'draft': false,
                'prerelease': false,
                'body': '',
                'html_url': 'https://example.com/150',
                'assets': const <dynamic>[],
              },
            ]),
          );
        }
        await request.response.close();
      });
      final base = 'http://${server.address.host}:${server.port}';
      final checker = AppUpdateChecker(
        releasesApiUrl: '$base/releases',
        manifestUrls: <String>['$base/manifest.json'],
        flavor: 'auth',
      );
      final latest = await checker.fetchLatest();
      expect(latest?.version, const AppVersion(2026, 12, 151, 202612151));
      expect(latest?.apkName, 'new.apk');
    });

    test('已下载整包大小对得上直接复用，不联网重下', () async {
      final dir = await Directory.systemTemp.createTemp('app_update_reuse');
      addTearDown(() => dir.delete(recursive: true));
      final updateDir = Directory('${dir.path}/app_update')
        ..createSync(recursive: true);
      File('${updateDir.path}/hmfq.apk').writeAsBytesSync(List.filled(10, 7));
      final checker = AppUpdateChecker(supportDirFactory: () => dir);
      const release = AppReleaseInfo(
        version: AppVersion(2026, 12, 151),
        tag: 'v2026.12.151',
        name: 'v2026.12.151',
        notes: '',
        htmlUrl: 'https://example.com',
        apkUrl: 'https://127.0.0.1:1/never.apk',
        apkName: 'hmfq.apk',
        apkSize: 10,
      );
      final file = await checker.downloadApk(release);
      expect(await file.length(), 10);
    });

    test('最新版也可点下载重新安装，手动钮不以有无更新为门', () {
      const latest = AppReleaseInfo(
        version: AppVersion(2026, 12, 153, 202612153),
        tag: 'v2026.12.153',
        name: 'v2026.12.153',
        notes: '',
        htmlUrl: 'https://example.com',
        apkUrl: 'https://example.com/hmfq.apk',
        apkName: 'hmfq.apk',
      );
      // 已装同版（无更新）照显手动下载重装；非安卓/无包不显。
      expect(
        showManualDownloadInstall(isAndroid: true, latest: latest),
        isTrue,
      );
      expect(
        showManualDownloadInstall(isAndroid: false, latest: latest),
        isFalse,
      );
      expect(showManualDownloadInstall(isAndroid: true, latest: null), isFalse);
    });

    test('整包不用安装走热更新：补丁覆盖最新整包不走安装', () {
      const current = AppVersion(2026, 12, 152, 202612152);
      const latest = AppReleaseInfo(
        version: AppVersion(2026, 12, 153, 202612153),
        tag: 'v2026.12.153',
        name: 'v2026.12.153',
        notes: '',
        htmlUrl: 'https://example.com',
        apkUrl: 'https://example.com/hmfq.apk',
        apkName: 'hmfq.apk',
      );
      // 152 吃到目标 153 的补丁：整包内容已热更，不用安装。
      expect(
        wholePackageUpdateRoute(
          current: current,
          latest: latest,
          hotCoveredTargetVersionCode: 202612153,
          hotCheckFinished: true,
        ),
        WholePackageUpdateRoute.hotUpdate,
      );
      // 热更新还没查完：先查热更新，不抢先装整包。
      expect(
        wholePackageUpdateRoute(
          current: current,
          latest: latest,
          hotCoveredTargetVersionCode: 0,
          hotCheckFinished: false,
        ),
        WholePackageUpdateRoute.checkHotFirst,
      );
      // 查完未覆盖（补丁未发/含系统声明变更）：手动安装兜底。
      expect(
        wholePackageUpdateRoute(
          current: current,
          latest: latest,
          hotCoveredTargetVersionCode: 202612152,
          hotCheckFinished: true,
        ),
        WholePackageUpdateRoute.manualInstall,
      );
      // 已装最新整包：无更新，手动重装钮口径不变。
      expect(
        wholePackageUpdateRoute(
          current: const AppVersion(2026, 12, 153, 202612153),
          latest: latest,
          hotCoveredTargetVersionCode: 0,
          hotCheckFinished: true,
        ),
        WholePackageUpdateRoute.upToDate,
      );
    });
  });
}
