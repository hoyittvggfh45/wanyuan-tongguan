import 'dart:async';

import 'package:flutter/material.dart';

import '../services/app_variant.dart';

/// 本地数据后台装载完成信号（2026-12-22 用户令启动直接进
/// 界面）：界面先挂、装载后台跑，各页靠此信号在数据就绪后
/// 补订阅/刷新，不再整屏等「正在读取本地数据」。
final startupLocalDataReady = ValueNotifier<bool>(false);

/// 本地服务（后端核心）后台启动完成信号：同上，界面不等
/// 「正在启动本地服务」，就绪后各页自行刷新。
final startupBackendReady = ValueNotifier<bool>(false);

/// 启动兜底门（2026-12-12 12.95 白屏定根后新增；2026-12-22
/// 用户令改界面先行：启动读取本地数据/本地服务不要出现，
/// 直接进软件界面后台一直挂着）。
///
/// 主界面首帧即挂载，装配（鉴权自检/运行时准备）全后台跑；
/// 只有装配真失败才盖错误页重试（鉴权判定篡改在装配内
/// 直接退出，不靠此门拦界面；TG 鉴权页由主界面内层按
/// 鉴权状态盖，口径不变）。
class StartupGate extends StatefulWidget {
  const StartupGate({super.key, required this.boot, required this.child});

  /// 启动装配（鉴权/运行时准备）。抛错进错误页可重试。
  final Future<void> Function() boot;

  /// 装配成功后显示的主界面。
  final Widget child;

  @override
  State<StartupGate> createState() => _StartupGateState();
}

class _StartupGateState extends State<StartupGate> {
  Object? _error;
  bool _running = false;

  @override
  void initState() {
    super.initState();
    _run();
  }

  Future<void> _run() async {
    if (_running) return;
    _running = true;
    if (mounted) {
      setState(() => _error = null);
    }
    try {
      await widget.boot();
    } catch (error) {
      if (mounted) setState(() => _error = error);
    } finally {
      _running = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final error = _error;
    // 界面先行：装配未完也直接显主界面（后台一直挂着装载），
    // 不再整屏「正在启动…」；装配真失败才盖错误页重试。
    return Stack(
      alignment: Alignment.topLeft,
      textDirection: TextDirection.ltr,
      children: [
        widget.child,
        if (error != null)
          Positioned.fill(
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              home: Scaffold(
                body: SafeArea(
                  child: Center(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Text(
                            kAppDisplayName,
                            style: TextStyle(
                              fontSize: 22,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 20),
                          const Icon(Icons.error_outline, size: 36),
                          const SizedBox(height: 16),
                          const Text('启动失败，请重试。', textAlign: TextAlign.center),
                          const SizedBox(height: 8),
                          Text(
                            '$error',
                            textAlign: TextAlign.center,
                            style: const TextStyle(fontSize: 12),
                          ),
                          const SizedBox(height: 16),
                          OutlinedButton(
                            onPressed: _run,
                            child: const Text('重试'),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// 全局构建异常兜底：release 下默认 ErrorWidget 是灰白空块，
/// 看起来就是白屏。换成中文错误页（不吞异常，日志照常记）。
Widget startupErrorWidget(FlutterErrorDetails details) {
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    home: Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.error_outline, size: 36),
                const SizedBox(height: 16),
                const Text('界面加载失败，请重启应用。', textAlign: TextAlign.center),
                const SizedBox(height: 8),
                Text(
                  '${details.exception}',
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 12),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}
