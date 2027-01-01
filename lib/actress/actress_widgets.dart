import 'dart:async';

import 'package:flutter/material.dart';

import '../models/media_item.dart';
import '../services/listening_session.dart';
import '../widgets/home/home_media_card.dart' show StoryCover;
import 'actress_avatar.dart';
import 'actress_database.dart';
import 'actress_film_library.dart';
import 'actress_models.dart';
import 'actress_adapter_models.dart';

/// 无头像占位用的渐变色板：按名字哈希确定性取一对，同人同渐变。
const _actressPlaceholderGradients = <(Color, Color)>[
  (Color(0xFF7C4DFF), Color(0xFF18FFFF)),
  (Color(0xFFFF6E40), Color(0xFFFFD740)),
  (Color(0xFF00BFA5), Color(0xFF64FFDA)),
  (Color(0xFFFF4081), Color(0xFF7C4DFF)),
  (Color(0xFF2979FF), Color(0xFF00E5FF)),
  (Color(0xFF76FF03), Color(0xFF00BFA5)),
];

/// 作品封面兜底取数（2027-01-01 用户令）：头像全链失败后
/// 取该演员作品封面居中裁切显示。按 personId 进程缓存一份
/// 查询（列表滚动反复进出不重复查库），只在头像失败时才
/// 真查（回调懒执行），不卡列表滚动。
final _coverFallbackCache = <int, Future<List<String>>>{};

AvatarCoverFallback coverFallbackForPerson(
  ActressDatabase database,
  int personId,
) {
  return () => _coverFallbackCache.putIfAbsent(
    personId,
    () => database
        .randomWorkCoverUrlsForPerson(personId, limit: 8)
        .catchError((_) => <String>[]),
  );
}

/// 人物头像：圆图；无头像/加载中/加载失败时显示渐变底 + 姓氏大字
/// （名字首字），不用人物图标。加载走共用多地址入口
/// （[ActressAvatarImage]）：库里地址打不开时按名换 JavDB/
/// 潮流的同人头像，jdbstatic 的加密图也解得出（旧版直接
/// Image.network，那批头像必然打不开）。
class ActressAvatar extends StatelessWidget {
  const ActressAvatar({
    super.key,
    required this.avatarUrl,
    this.name = '',
    this.radius = 24,
    this.resolver,
    this.fetchBytes,
    this.database,
    this.personId,
  });

  final String avatarUrl;
  final String name;
  final double radius;

  /// 伪演员头像轮换取数（2026-12-21 用户令）：名字是素人/
  /// 女子大生等归属桶且给了库与人物 id 时，头像改从名下
  /// 作品封面轮换显示，不再只显首字占位；其余人不受影响。
  final ActressDatabase? database;
  final int? personId;

  /// 测试注入（生产为空走共用单例/默认取数）。
  final ActressAvatarResolver? resolver;
  final AvatarRawFetch? fetchBytes;

  Widget _placeholder(BuildContext context) {
    final initial = name.isEmpty ? '' : String.fromCharCode(name.runes.first);
    final hash = name.runes.fold(0, (sum, rune) => sum + rune);
    final colors =
        _actressPlaceholderGradients[hash %
            _actressPlaceholderGradients.length];
    return Container(
      width: radius * 2,
      height: radius * 2,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: LinearGradient(
          colors: [colors.$1, colors.$2],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
      ),
      alignment: Alignment.center,
      child: Text(
        initial,
        style: TextStyle(
          fontSize: radius * 0.95,
          fontWeight: FontWeight.w700,
          color: Colors.white,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final placeholder = _placeholder(context);
    return ClipOval(
      child: SizedBox(
        width: radius * 2,
        height: radius * 2,
        child:
            actressPseudoNames.contains(name.trim()) &&
                database != null &&
                personId != null
            ? AmateurRotatingCover(
                database: database!,
                personId: personId!,
                placeholder: placeholder,
              )
            : ActressAvatarImage(
                name: name,
                candidates: [avatarUrl],
                placeholder: placeholder,
                resolver: resolver,
                fetchBytes: fetchBytes,
                coverFallback: database != null && personId != null
                    ? coverFallbackForPerson(database!, personId!)
                    : null,
              ),
      ),
    );
  }
}

/// 素人头像轮换（2026-12-21 用户令「素人头像随机从素人作品
/// 里随机5000个视频列表封面轮换显示」，同日再令「素人怎么
/// 还没头像」）：素人没有真人头像，名单卡/详情头像改从素人
/// 作品里随机抽最多 5000 张封面每 3 秒轮换。
///
/// 先出图再补满：先抽一小批（30 张）立刻显示，后台再抽满
/// 5000 张换池——旧实现等 5000 张全查完才显示，素人 17.9
/// 万部作品的查询在手机上迟迟不回，头像一直是占位字。
/// 满池进进程缓存，切页回来直接显示不再重查。某张封面打
/// 不开立刻跳下一张并记黑名单，不定格占位。
class AmateurRotatingCover extends StatefulWidget {
  const AmateurRotatingCover({
    super.key,
    required this.database,
    required this.personId,
    required this.placeholder,
  });

  final ActressDatabase database;
  final int personId;
  final Widget placeholder;

  /// 满池进程缓存（personId → 封面池）：同进程内名单卡与
  /// 详情头像共用一份，不重复查库。
  static final _poolCache = <int, List<String>>{};
  static final _poolLoading = <int, Future<List<String>>>{};

  /// 测试清缓存（生产不调）。
  @visibleForTesting
  static void clearPoolCacheForTest() {
    _poolCache.clear();
    _poolLoading.clear();
  }

  @override
  State<AmateurRotatingCover> createState() => _AmateurRotatingCoverState();
}

class _AmateurRotatingCoverState extends State<AmateurRotatingCover> {
  Timer? _timer;
  var _covers = const <String>[];
  var _index = 0;
  final _failed = <String>{};

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(AmateurRotatingCover old) {
    super.didUpdateWidget(old);
    if (old.personId != widget.personId) {
      _covers = const [];
      _index = 0;
      _failed.clear();
      _load();
    }
  }

  Future<void> _load() async {
    final personId = widget.personId;
    final cached = AmateurRotatingCover._poolCache[personId];
    if (cached != null && cached.isNotEmpty) {
      _covers = cached;
      _startTimer();
      return;
    }
    try {
      // 第一批小抽样先出图，不等满池。
      final first = await widget.database.randomWorkCoverUrlsForPerson(
        personId,
        limit: 30,
      );
      if (!mounted || widget.personId != personId) return;
      if (first.isNotEmpty) {
        setState(() {
          _covers = first;
          _index = 0;
        });
        _startTimer();
      }
      // 后台补满 5000 张（同进程只查一次，名单卡与详情共用）。
      final full = await (AmateurRotatingCover._poolLoading[personId] ??= widget
          .database
          .randomWorkCoverUrlsForPerson(personId, limit: 5000)
          .whenComplete(
            () => AmateurRotatingCover._poolLoading.remove(personId),
          ));
      if (full.isNotEmpty) {
        AmateurRotatingCover._poolCache[personId] = full;
      }
      if (!mounted || widget.personId != personId || full.isEmpty) return;
      setState(() {
        _covers = full;
        _index = 0;
      });
      _startTimer();
    } catch (_) {
      // 取不到仍显占位字，不堵名单/详情。
    }
  }

  void _startTimer() {
    _timer?.cancel();
    if (_covers.length < 2) return;
    _timer = Timer.periodic(const Duration(seconds: 3), (_) {
      if (!mounted) return;
      // 听书中不轮换封面：列表压在听书页下每 3 秒解新图，
      // 图片缓存刚清完又被填回去（三报仍重启）。
      if (ListeningSession.instance.active) return;
      setState(() => _index = _nextIndex(_index));
    });
  }

  int _nextIndex(int from) {
    for (var step = 1; step <= _covers.length; step++) {
      final next = (from + step) % _covers.length;
      if (!_failed.contains(_covers[next])) return next;
    }
    return from;
  }

  void _onCoverError(String cover) {
    if (!mounted || _failed.contains(cover)) return;
    _failed.add(cover);
    // 下一帧再换，避免在图片错误回调里同步重建。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _covers.isEmpty) return;
      if (_covers[_index % _covers.length] != cover) return;
      setState(() => _index = _nextIndex(_index));
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_covers.isEmpty) return widget.placeholder;
    final cover = _covers[_index % _covers.length];
    return StoryCover(
      key: const ValueKey('actress-amateur-rotating-cover'),
      item: MediaItem(
        id: 'amateur-cover-$_index',
        title: '素人',
        cover: cover,
        author: '',
        badge: '',
        ep: '',
        kind: 'film',
      ),
      cacheWidth: 320,
      onLoadError: () => _onCoverError(cover),
    );
  }
}

/// 作品卡片用的 Drama：与站内视频卡片同一形态（DramaTile）。
///
/// - 有封面：用搜索命中原站的 Drama（source/id/cover 均来自命中），
///   封面解析才能走通；站源身份只在这里内部流转，界面不显示；
/// - 无封面：id 留空，DramaCover 直接画渐变占位（不走封面请求，
///   不会出现“重试海报”按钮），标题与副标题照常显示。
Drama actressWorkDrama(ActressWork work) {
  if (work.hasCover) {
    return Drama(
      id: work.coverDramaId,
      // 2026-11-22 修：coverSource 是库里的 vod_play_from 原样
      //（whos.tv / mjv011），取封面只认归一化站 id（whos / mjv），
      // 不归一化就取不到图——作品网格整片灰块就是这么来的。
      source: filmSiteId(work.coverSource),
      title: work.displayTitle,
      cover: work.coverUrl,
    );
  }
  return Drama(id: '', source: '', title: work.displayTitle);
}

/// 作品卡片副标题：日期 + 番号（标题已是番号时只剩日期）。
String actressWorkSubtitle(ActressWork work) => work.displaySubtitle;

/// 性别 chip 文案：未知性别显示为空（只在“全部”里出现）。
String actressSexLabel(String sex) => switch (sex) {
  'female' => '女',
  'male' => '男',
  _ => '',
};
