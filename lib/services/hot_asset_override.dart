// 热更新资产覆盖层（2026-12-19 用户令「哪些不能通过热更新
// 的要让他通过热更新更新」）：补丁包 assets/** 落盘到
// filesDir/hotpatch/bundle-*/assets/，读资产先查覆盖层、
// 没有再读包内 rootBundle。站点库/config/jar/海阔运行时/
// 模板等功能资产随补丁包更新，不用发整包。覆盖目录由原生
// status 的 bundleDir 下发，热更新网关读 status 时登记到
// 这里；本文件不依赖热更新服务，避免循环引用。
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

class HotAssetOverride {
  HotAssetOverride._();

  /// 覆盖资产根目录（…/bundle-*/assets），null=无补丁包资产。
  static String? dir;

  static void register(String? bundleDir) {
    if (bundleDir == null || bundleDir.isEmpty) return;
    dir = '$bundleDir/assets';
  }

  /// 覆盖层里该资产的文件，路径穿越/绝对路径一律不认。
  /// 补丁瘦身（2026-12-24 用户令「补丁不要那么大」）：bundle
  /// 里资产只带一份 assets/<路径>，落盘即 bundle/assets/<路径>；
  /// 读点传的 assetPath 本身带 assets/ 前缀，拼路径先剥掉，
  /// 不再像旧包那样 assets/assets/ 双份各带一遍（pan.jar
  /// 一份 6.8MB、双份白多下 6.8MB）。
  static File? fileFor(String assetPath) {
    final root = dir;
    if (root == null) return null;
    if (assetPath.startsWith('/') || assetPath.split('/').contains('..')) {
      return null;
    }
    final rel = assetPath.startsWith('assets/')
        ? assetPath.substring('assets/'.length)
        : assetPath;
    if (rel.isEmpty) return null;
    return File('$root/$rel');
  }

  static Future<ByteData?> loadOverride(String assetPath) async {
    final file = fileFor(assetPath);
    if (file == null) return null;
    try {
      if (await file.exists()) {
        final bytes = await file.readAsBytes();
        return ByteData.sublistView(bytes);
      }
      // 旧补丁包（65 及以前）资产是 assets/assets/ 双份落盘，
      // 升级过渡期旧 bundle 还在时按旧路径兜底读一份。
      final root = dir;
      if (root != null && assetPath.startsWith('assets/')) {
        final legacy = File('$root/$assetPath');
        if (await legacy.exists()) {
          final bytes = await legacy.readAsBytes();
          return ByteData.sublistView(bytes);
        }
      }
      return null;
    } catch (_) {
      return null;
    }
  }
}

/// 读资产统一入口：补丁包覆盖优先，包内兜底。功能资产读点
/// 一律走这里，资产才能随热更新下发。
class HotAssets {
  HotAssets._();

  static Future<ByteData> load(String assetPath) async {
    final override = await HotAssetOverride.loadOverride(assetPath);
    if (override != null) return override;
    return rootBundle.load(assetPath);
  }

  static Future<String> loadString(String assetPath) async {
    final data = await load(assetPath);
    return utf8.decode(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
    );
  }
}
