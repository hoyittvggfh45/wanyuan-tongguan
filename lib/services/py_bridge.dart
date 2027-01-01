import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

class PyRuntimeStatus {
  const PyRuntimeStatus({
    required this.available,
    this.python = '',
    this.detail = '',
  });

  final bool available;
  final String python;
  final String detail;

  String get notReadyMessage =>
      'Python 运行时未就绪：当前安装包未包含可用的 CPython 运行时。'
      '该站已导入并可见，但需要使用带 Python 桥的安装包打开。'
      '${detail.isEmpty ? '' : '（$detail）'}';
}

class PyValidation {
  const PyValidation({
    required this.ok,
    required this.hasSpider,
    required this.missing,
    required this.error,
    this.mode = 'full',
    this.methods = const [],
  });

  final bool ok;
  final bool hasSpider;
  final List<String> missing;
  final String error;

  /// full=完整蜘蛛；playOnly=只有播放方法、爬不了列表。
  final String mode;
  final List<String> methods;

  factory PyValidation.fromJson(Map<String, dynamic> json) => PyValidation(
    ok: json['ok'] == true,
    hasSpider: json['hasSpider'] == true,
    missing: (json['missing'] as List? ?? const [])
        .map((value) => value.toString())
        .toList(),
    error: json['error'] as String? ?? '',
    mode: json['mode'] as String? ?? 'full',
    methods: (json['methods'] as List? ?? const [])
        .map((value) => value.toString())
        .toList(),
  );
}

class PyBridge {
  PyBridge._();

  static const _channel = MethodChannel('juhe/pybridge');
  static PyRuntimeStatus? _statusCache;

  static Future<PyRuntimeStatus> status({bool force = false}) async {
    if (!force && _statusCache != null) return _statusCache!;
    final status = await _probe();
    if (status.available) {
      _statusCache = status;
    } else {
      _statusCache = null;
    }
    return status;
  }

  static Future<PyRuntimeStatus> _probe() async {
    if (!Platform.isAndroid) {
      return PyRuntimeStatus(
        available: false,
        detail: Platform.isIOS ? '苹果版暂不支持 py 源（iOS 无 Python 运行时）' : 'Python 桥仅支持 Android',
      );
    }
    try {
      final raw = await _channel.invokeMethod<String>('status');
      final decoded = jsonDecode(raw ?? '{}') as Map<String, dynamic>;
      if (decoded['available'] == true) {
        return PyRuntimeStatus(
          available: true,
          python: decoded['python'] as String? ?? '',
        );
      }
      return const PyRuntimeStatus(available: false, detail: '桥未报告可用');
    } on MissingPluginException {
      return const PyRuntimeStatus(available: false, detail: '安装包未集成 Python 桥');
    } on PlatformException catch (error) {
      return PyRuntimeStatus(
        available: false,
        detail: error.message ?? '桥启动失败',
      );
    } catch (error) {
      return PyRuntimeStatus(available: false, detail: error.toString());
    }
  }

  static Future<void> ensureReady() async {
    final status = await PyBridge.status();
    if (!status.available) throw StateError(status.notReadyMessage);
  }

  static Future<PyValidation?> validate(String source) async {
    final status = await PyBridge.status();
    if (!status.available) return null;
    try {
      final raw = await _channel.invokeMethod<String>('validate', {
        'source': source,
      });
      return PyValidation.fromJson(
        Map<String, dynamic>.from(jsonDecode(raw ?? '{}') as Map),
      );
    } on PlatformException catch (error) {
      throw StateError('蜘蛛校验失败：${error.message ?? error.code}');
    }
  }

  /// 通用 Termux 脚本随包直跑（2026-12-18 用户令：导入
  /// 这类 py 直接自动运行爬虫）：Chaquopy Python 3.11 +
  /// 随包依赖（requests/pycryptodome/bs4/lxml/pyquery/
  /// cloudscraper/websocket/httpx）直接 exec，工作目录与
  /// 保存统一 [workDir]，[args] 是自动选的爬取动作参数，
  /// 输出实时写 [logFile] 供 Dart 轮询进日志框。原生旧包
  /// 没有 runScript 方法时回 null，调用方自动装 python
  /// 工具包续跑，不停在缺工具。
  static Future<({bool ok, int exitCode, String output})?> runGenericScript(
    String name,
    String source, {
    required String workDir,
    List<String> args = const [],
    List<String> extraPaths = const [],
    String? logFile,
    Duration timeout = const Duration(seconds: 300),
  }) async {
    final status = await PyBridge.status();
    if (!status.available) return null;
    try {
      final raw = await _channel
          .invokeMethod<String>('runScript', {
            'name': name,
            'source': source,
            'workDir': workDir,
            'args': args,
            'extraPaths': extraPaths,
            'logFile': ?logFile,
          })
          .timeout(timeout);
      final decoded = Map<String, dynamic>.from(jsonDecode(raw ?? '{}') as Map);
      return (
        ok: decoded['ok'] == true,
        exitCode: (decoded['exitCode'] as num?)?.toInt() ?? -1,
        output: '${decoded['output'] ?? ''}',
      );
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// 单步调用默认硬顶：一次蜘蛛调用超过此时长按超时论、
  /// dispose 掉蜘蛛实例。默认 70 秒是全树既有口径；个别实测
  /// 就是慢的调用方（py 线路探活的慢源：javmenu/memojav 单次
  /// searchContent 实测 91–124 秒）经 [callRaw] 的 stepTimeout
  /// 参数或 [withStepTimeout] 区作用域显式放长，只影响自己
  /// 那条链。（2026-11-30 整搬批切片 3 补齐，与火蚁同口径。）
  static const stepTimeout = Duration(seconds: 70);

  /// [withStepTimeout] 的区键：值只在该区内的异步链上可见，
  /// 并发探活各走各的区、互不污染。
  static const Symbol stepTimeoutZoneKey = #fanrenPyBridgeStepTimeout;

  /// 在 [body] 的异步链内把桥单步时限放长到 [timeout]：
  /// 链内所有未显式传 stepTimeout 的 [callRaw] 都按这个值
  /// 封顶，链外（含并发的其他链）一律仍是默认 [stepTimeout]。
  static Future<T> withStepTimeout<T>(
    Duration timeout,
    Future<T> Function() body,
  ) => runZoned(body, zoneValues: {stepTimeoutZoneKey: timeout});

  static Future<Map<String, dynamic>> call(
    String path,
    Map<String, dynamic> request, {
    Duration? stepTimeout,
  }) async {
    final data = await callRaw(path, request, stepTimeout: stepTimeout);
    return data is Map ? Map<String, dynamic>.from(data) : <String, dynamic>{};
  }

  static Future<dynamic> callRaw(
    String path,
    Map<String, dynamic> request, {
    Duration? stepTimeout,
  }) async {
    await ensureReady();
    final action = request['action']?.toString() ?? '';
    // 优先级：显式参数 > withStepTimeout 区值 > 默认硬顶。
    final effectiveStepTimeout =
        stepTimeout ??
        Zone.current[stepTimeoutZoneKey] as Duration? ??
        PyBridge.stepTimeout;
    try {
      final raw = await _channel
          .invokeMethod<String>('call', {
            'path': path,
            'request': jsonEncode(request),
          })
          .timeout(effectiveStepTimeout);
      final decoded = Map<String, dynamic>.from(jsonDecode(raw ?? '{}') as Map);
      if (decoded['ok'] != true) {
        throw StateError(
          'py 蜘蛛执行失败（步骤=$path/$action）：${decoded['error'] ?? '未知错误'}',
        );
      }
      return decoded['data'];
    } on TimeoutException {
      unawaited(dispose(path));
      throw StateError(
        'py 蜘蛛执行超时（${effectiveStepTimeout.inSeconds} 秒，步骤=$path/$action）：蜘蛛可能在等上游响应，请重试或换集',
      );
    } on PlatformException catch (error) {
      throw StateError(
        'py 蜘蛛执行失败（步骤=$path/$action）：${error.message ?? error.code}',
      );
    }
  }

  static Future<void> dispose(String path) async {
    try {
      await _channel.invokeMethod<String>('dispose', {'path': path});
    } catch (_) {}
  }

  static Future<void> disposeAll() async {
    try {
      await _channel.invokeMethod<String>('disposeAll');
    } catch (_) {}
  }

  /// 壳出口代理交给 py 宿主（2026-12-19 用户令自定义代理）：
  /// 与 Rust 核心/jar 同一份系统代理，py 取页默认走它，蜘蛛
  /// 自己传 proxies 时以蜘蛛的为准；空串清掉回直连。
  static Future<bool> setProxy(String url) async {
    try {
      await _channel.invokeMethod<String>('setProxy', {'url': url});
      return true;
    } catch (_) {
      return false;
    }
  }
}
