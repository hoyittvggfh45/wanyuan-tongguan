import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/main.dart' as app;
import 'package:fqapp/services/library_store.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('retrying initialization retains existing Hive history', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final tempRoot = Directory.systemTemp.absolute;
    late Directory directory;
    late Box<dynamic> history;
    final record = {
      'id': 'kept',
      'kind': 'book',
      'title': '已保存作品',
      'chapterId': 'chapter-7',
      'episode': 6,
      'position': 73.5,
    };
    await tester.runAsync(() async {
      directory = await tempRoot.createTemp('fqapp-bootstrap-');
      Hive.init(directory.path);
      history = await Hive.openBox<dynamic>('history');
      await Hive.openBox<dynamic>('read_time');
      // 已看集 box 也在 LibraryStore.init 里开箱（F07），同样要预开，
      // 否则 openBox 落在 widget 测试的 fake-async 路径上不会完成。
      await Hive.openBox<dynamic>('watched_episodes');
      await history.put('kept', record);
    });
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        await Hive.close();
        if (directory.absolute.parent.path != tempRoot.path) {
          throw StateError('Temporary directory escaped its parent');
        }
        await directory.delete(recursive: true);
      });
    });
    var attempts = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: app.AppBootstrap(
          initializer: () async {
            attempts++;
            // 开箱是真文件 I/O，fake-async 区里不会完成，走 runAsync。
            await tester.runAsync(() => LibraryStore.instance.init());
            if (attempts == 1) throw StateError('transient startup failure');
          },
          child: const Text('ready'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    // 界面先行：失败只顶横幅，主界面照常在下面。
    expect(find.textContaining('无法读取本地数据'), findsOneWidget);
    expect(find.text('ready'), findsOneWidget);
    expect(history.get('kept'), record);
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(find.textContaining('无法读取本地数据'), findsNothing);
    expect(find.text('ready'), findsOneWidget);
    expect(attempts, 2);
    expect(history.get('kept'), record);
    expect(
      (await LibraryStore.instance.historyEntry('kept'))?['position'],
      73.5,
    );
  });

  testWidgets('bootstrap mounts pages immediately, failure banner retries', (
    tester,
  ) async {
    final first = Completer<void>();
    final retry = Completer<void>();
    var attempts = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: app.AppBootstrap(
          initializer: () => ++attempts == 1 ? first.future : retry.future,
          child: const Text('ready'),
        ),
      ),
    );
    // 界面先行：装载未完主界面已挂，不整屏转圈。
    expect(find.text('ready'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(attempts, 1);
    first.completeError(StateError('cannot open stored data'));
    await tester.pump();
    expect(find.textContaining('无法读取本地数据'), findsOneWidget);
    expect(find.text('ready'), findsOneWidget);
    final button = tester.widget<TextButton>(find.byType(TextButton));
    button.onPressed!();
    button.onPressed!();
    await tester.pump();
    expect(attempts, 2);
    expect(find.text('ready'), findsOneWidget);
    retry.complete();
    await tester.pump();
    expect(find.text('ready'), findsOneWidget);
    expect(find.textContaining('无法读取本地数据'), findsNothing);
  });

  testWidgets('disposing a pending bootstrap ignores its late completion', (
    tester,
  ) async {
    final initialized = Completer<void>();
    await tester.pumpWidget(
      MaterialApp(
        home: app.AppBootstrap(
          initializer: () => initialized.future,
          child: const Text('ready'),
        ),
      ),
    );
    await tester.pumpWidget(const SizedBox.shrink());
    initialized.completeError(StateError('late initialization error'));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('backend starts before local data init completes', (
    tester,
  ) async {
    final localInit = Completer<void>();
    var backendStarted = false;
    await tester.pumpWidget(
      MaterialApp(
        home: app.AppBootstrap(
          initializer: () => localInit.future,
          backendStarter: () async {
            backendStarted = true;
          },
          child: const Text('ready'),
        ),
      ),
    );
    await tester.pump();
    expect(backendStarted, isTrue);
    expect(find.text('ready'), findsOneWidget);
    localInit.complete();
    await tester.pump();
    expect(find.text('ready'), findsOneWidget);
  });

  testWidgets('backend failure does not fail the bootstrap gate', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: app.AppBootstrap(
          initializer: () async {},
          backendStarter: () async {
            throw StateError('backend down');
          },
          child: const Text('ready'),
        ),
      ),
    );
    // No pumpAndSettle: it advances the fake clock past the next test's
    // AnimationController start and trips its elapsed-time assertion.
    await tester.pump();
    await tester.pump();
    // Backend errors are owned by RootShell's UI, not the bootstrap gate.
    expect(find.text('ready'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('data directory failure renders a retryable screen', (
    tester,
  ) async {
    // 不走 app.main()：main 第一步是鉴权门（真网络拉取），本例只验
    // 本地数据门的失败面。注入与默认 initializer 同路的
    // Hive.initFlutter（默认路先过鉴权承重检查，测试里不跑鉴权），
    // 让 path_provider 文档目录抛错。
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    var attempts = 0;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getApplicationDocumentsDirectory') attempts++;
      throw PlatformException(
        code: 'unavailable',
        message: 'private-storage-path',
      );
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    await tester.pumpWidget(
      MaterialApp(
        home: app.AppBootstrap(
          initializer: () => Hive.initFlutter(),
          child: const Text('ready'),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.textContaining('无法读取本地数据'), findsOneWidget);
    expect(find.text('ready'), findsOneWidget);
    expect(find.textContaining('private-storage-path'), findsNothing);
    expect(attempts, 1);
    await tester.tap(find.text('重试'));
    await tester.pump();
    await tester.pump();
    expect(attempts, 2);
    expect(find.textContaining('无法读取本地数据'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
