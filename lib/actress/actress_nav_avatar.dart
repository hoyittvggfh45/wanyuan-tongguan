import 'dart:async';

import 'package:flutter/material.dart';

import 'actress_avatar.dart';
import 'actress_database.dart' show SqfliteActressDatabase, actressPseudoNames;
import '../services/listening_session.dart';
import 'actress_models.dart' show ActressSexFilter;

/// 底栏演员库图标：女优头像圆形图定时轮换（2026-12-09 用户令）。
/// 无数据/加载失败回落原图标；入口显隐仍由底栏定义方控制
/// （18 关/空壳未装模块时整入口不出现，本组件不参与判定）。
class ActressNavAvatarIcon extends StatefulWidget {
  const ActressNavAvatarIcon({
    super.key,
    required this.fallback,
    this.size = 22,
    this.loader,
    this.interval = const Duration(seconds: 30),
  });

  final Widget fallback;
  final double size;

  /// 测试注入：头像名单（名+地址）。
  final Future<List<({String name, String url})>> Function()? loader;
  final Duration interval;

  @override
  State<ActressNavAvatarIcon> createState() => _ActressNavAvatarIconState();
}

/// 轮换下标（纯函数）：空名单回 -1。
int actressNavAvatarIndex(int tick, int count) =>
    count <= 0 ? -1 : tick % count;

class _ActressNavAvatarIconState extends State<ActressNavAvatarIcon> {
  List<({String name, String url})> _entries = const [];
  var _tick = 0;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
    _timer = Timer.periodic(widget.interval, (_) {
      // 听书中不轮换底栏头像：每 30 秒解一张新图回填图片
      // 缓存，听久了内存又涨回查杀线（三报仍重启）。
      if (ListeningSession.instance.active) return;
      if (mounted && _entries.length > 1) setState(() => _tick++);
    });
  }

  Future<void> _load() async {
    try {
      final entries = await (widget.loader?.call() ?? _defaultLoad());
      if (mounted && entries.isNotEmpty) {
        setState(() => _entries = entries);
      }
    } catch (_) {
      // 取不到留空，回落原图标。
    }
  }

  Future<List<({String name, String url})>> _defaultLoad() async {
    final persons = await SqfliteActressDatabase.instance
        .allPersonsForRanking(sex: ActressSexFilter.all);
    final entries = <({String name, String url})>[];
    for (final person in persons) {
      final url = person.avatarUrl.trim();
      final name = person.displayName.trim();
      if (url.isEmpty || name.isEmpty) continue;
      if (actressPseudoNames.contains(name)) continue;
      entries.add((name: name, url: url));
      if (entries.length >= 24) break;
    }
    return entries;
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final index = actressNavAvatarIndex(_tick, _entries.length);
    if (index < 0) return widget.fallback;
    final entry = _entries[index];
    return ClipOval(
      child: SizedBox(
        width: widget.size,
        height: widget.size,
        child: ActressAvatarImage(
          key: ValueKey('nav-avatar-${entry.name}'),
          name: entry.name,
          candidates: [entry.url],
          placeholder: widget.fallback,
        ),
      ),
    );
  }
}
