// 聚多星适配（用户 2026-12-23 上传源码 zip 令「能不能适配能不能
// 让他播放」）：Go 后端（刷剧抖音/小红书/聚推/剧场 + 阅听阅读/
// 漫画/听书，音乐模式已按全删定版剔除）编 arm64 可执行文件随
// 补丁包 exec/juduoxing 下发，本服务拉起它监听 127.0.0.1:2577，
// 页面 WebView 打开本地页，页内播放走后端流代理。直接 exec 被
// W^X/SELinux 拒时走 /system/bin/linker64 拉起同一 ELF（与
// CrawlerToolPlugin 同路）。
import 'dart:async';
import 'dart:io';

import 'hot_asset_override.dart';

class JuduoxingService {
  JuduoxingService._();
  static final JuduoxingService instance = JuduoxingService._();

  static const int port = 2577;
  static const String homeUrl = 'http://127.0.0.1:$port/';

  Process? _process;
  String? lastError;

  /// 补丁包 exec 落点：bundleDir/exec/juduoxing。HotAssetOverride.dir
  /// 是 bundleDir/assets，上溯一层即 bundleDir。
  static String? execPathFromAssetsDir(String? assetsDir) {
    if (assetsDir == null || assetsDir.isEmpty) return null;
    final bundle = Directory(assetsDir).parent.path;
    return '$bundle/exec/juduoxing';
  }

  Future<bool> _healthy() async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 2);
    try {
      final req = await client.getUrl(Uri.parse('http://127.0.0.1:$port/health'));
      final resp = await req.close().timeout(const Duration(seconds: 3));
      await resp.drain<void>();
      return resp.statusCode == 200;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// 拉起后端并等健康检查通过；已在跑直接返回 true。
  Future<bool> ensureRunning() async {
    if (await _healthy()) return true;
    final execPath = execPathFromAssetsDir(HotAssetOverride.dir);
    if (execPath == null || !await File(execPath).exists()) {
      lastError = '聚多星后端未随补丁包下发（exec/juduoxing 缺失），更新补丁后再试';
      return false;
    }
    final workDir = Directory('${File(execPath).parent.parent.path}/juduoxing-data');
    await workDir.create(recursive: true);
    final args = ['-port', '$port'];
    try {
      _process = await Process.start(
        execPath,
        args,
        workingDirectory: workDir.path,
        mode: ProcessStartMode.detachedWithStdio,
      );
    } catch (_) {
      try {
        _process = await Process.start(
          '/system/bin/linker64',
          [execPath, ...args],
          workingDirectory: workDir.path,
          mode: ProcessStartMode.detachedWithStdio,
        );
      } catch (e) {
        lastError = '聚多星后端拉起失败：$e';
        return false;
      }
    }
    for (var i = 0; i < 30; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      if (await _healthy()) return true;
    }
    lastError = '聚多星后端启动超时，稍后重试';
    return false;
  }

  void stop() {
    _process?.kill();
    _process = null;
  }
}
