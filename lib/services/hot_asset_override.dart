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
  static File? fileFor(String assetPath) {
    final root = dir;
    if (root == null) return null;
    if (assetPath.startsWith('/') || assetPath.split('/').contains('..')) {
      return null;
    }
    final file = File('$root/$assetPath');
    return file;
  }

  static Future<ByteData?> loadOverride(String assetPath) async {
    final file = fileFor(assetPath);
    if (file == null) return null;
    try {
      if (!await file.exists()) return null;
      final bytes = await file.readAsBytes();
      return ByteData.sublistView(bytes);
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
