/// 网盘刮削新入库 TG 群通知收集器（2026-12-14 用户令
/// 「网盘+刮削这个功能能不能做 tg 机器人通知入库」
/// 「发群里」）。
///
/// 口径：
/// - 只报真新入库：队列刮成且非缓存命中才喂进来；同一
///   条目（itemKey）报过落盘记账，重刮/重开不重复报；
/// - 每部一条带封面（2026-12-14 20:28 用户令照入库卡
///   格式：番号/标题/年份/标签/演员/时长/字幕/资源版本
///   大小，字段取不到隐藏不编造）；攒批窗口只做同作合并
///   与防刷屏，服务端逐部发；
/// - 刮削成功与磁力离线成功两路都报（20:29 用户令），
///   同一番号两路/多版本在窗口内合并成一条（字段取全、
///   版本大小并列），已报账本按条目与番号双记不重复；
/// - 设置开关默认开可关（PanScrapeSettings.tgNotifyGroup，
///   喂入时由队列按当前设置判）；未绑定 TG 身份服务端
///   验凭证不过不发，壳侧无凭证直接不发；
/// - 发送失败回队退避重试（D27：旧口径本批直接丢弃、只
///   指望「下次同条目真刮成再报」，但已入库条目重刮是缓
///   存命中不再喂入，通知就此丢失）：失败批次合并回
///   pending，按重试次数退避再发，封顶后丢弃不记账；
///   不挡刮削。
library;

import 'dart:async';
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../auth/tg_group_auth.dart';

/// 一条待报入库作品。字段取不到留空/0，服务端隐藏该行。
class PanScrapeNotifyItem {
  const PanScrapeNotifyItem({
    required this.itemKey,
    required this.title,
    this.code = '',
    this.actresses = const [],
    this.cover = '',
    this.panName = '',
    this.year = 0,
    this.tags = const [],
    this.durationMinutes = 0,
    this.versionSizes = const [],
    this.subtitles = const [],
  });

  final String itemKey;
  final String title;
  final String code;
  final List<String> actresses;
  final String cover;
  final String panName;
  final int year;
  final List<String> tags;
  final int durationMinutes;

  /// 各版本文件大小（字节），多版本并列；未知为空。
  final List<int> versionSizes;

  /// 字幕标注（如「中字」），只认文件名/标题真标注。
  final List<String> subtitles;

  /// 同作合并键：有番号按番号（刮削/离线两路、多版本同作
  /// 合并），无番号按条目键。
  String get dedupeKey {
    final c = code.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]'), '');
    return c.isEmpty ? itemKey : 'code:$c';
  }

  /// 同作合并：字段取全（非空优先、名单并集、版本大小并列
  /// 去重），条目键保留先到者（账本另记番号键防两路重复）。
  PanScrapeNotifyItem mergedWith(PanScrapeNotifyItem other) {
    List<String> union(List<String> a, List<String> b) =>
        {...a, ...b}.where((e) => e.trim().isNotEmpty).toList();
    String pick(String a, String b) => a.trim().isNotEmpty ? a : b;
    return PanScrapeNotifyItem(
      itemKey: itemKey,
      title: pick(other.title, title).length >= title.length
          ? pick(other.title, title)
          : title,
      code: pick(code, other.code),
      actresses: union(actresses, other.actresses),
      cover: pick(cover, other.cover),
      panName: pick(panName, other.panName),
      year: year != 0 ? year : other.year,
      tags: union(tags, other.tags),
      durationMinutes: durationMinutes != 0
          ? durationMinutes
          : other.durationMinutes,
      versionSizes: {
        ...versionSizes,
        ...other.versionSizes,
      }.where((e) => e > 0).toList(),
      subtitles: union(subtitles, other.subtitles),
    );
  }

  Map<String, dynamic> toJson() => {
    'title': title,
    if (code.isNotEmpty) 'code': code,
    if (actresses.isNotEmpty) 'actresses': actresses,
    if (cover.isNotEmpty) 'cover': cover,
    if (panName.isNotEmpty) 'pan': panName,
    if (year > 0) 'year': year,
    if (tags.isNotEmpty) 'tags': tags,
    if (durationMinutes > 0) 'durationMinutes': durationMinutes,
    if (versionSizes.isNotEmpty) 'sizes': versionSizes,
    if (subtitles.isNotEmpty) 'subtitles': subtitles,
  };
}

/// 从文件名/标题认字幕标注（只认真标注，不猜）：中字类、
/// 英字、日字。认不到回空，通知隐藏字幕行。
List<String> panNotifySubtitles(String name) {
  final out = <String>[];
  if (RegExp(r'中文字幕|中英字幕|内嵌字幕|外挂字幕|简繁|双语|中字').hasMatch(name)) {
    out.add('中字');
  }
  if (RegExp(r'英文字幕|英字').hasMatch(name)) out.add('英字');
  if (RegExp(r'日文字幕|日字').hasMatch(name)) out.add('日字');
  return out;
}

/// 发行日取年份（取不到 0 隐藏）。
int panNotifyYear(String releaseDate) {
  final m = RegExp(r'(19|20)\d{2}').firstMatch(releaseDate);
  return m == null ? 0 : int.parse(m.group(0)!);
}

/// 发送口（测试注入点）：回 true＝服务端已发群。
typedef PanScrapeNotifySender =
    Future<bool> Function(List<PanScrapeNotifyItem> items);

class PanScrapeTgNotify {
  PanScrapeTgNotify({
    PanScrapeNotifySender? sender,
    this.window = const Duration(seconds: 90),
    this.maxBatch = 20,
    this.retryBaseDelay = const Duration(seconds: 30),
    this.maxSendAttempts = 5,
    Future<SharedPreferences> Function()? prefsProvider,
  }) : _sender = sender ?? _defaultSender,
       _prefsProvider = prefsProvider ?? SharedPreferences.getInstance;

  /// 发送失败的退避基数：第 n 次失败等 retryBaseDelay*n 再发。
  final Duration retryBaseDelay;

  /// 一批最多发送尝试次数，超了丢弃（不记账）。
  final int maxSendAttempts;

  static final PanScrapeTgNotify instance = PanScrapeTgNotify();

  static const String _kNotified = 'pan_scrape_tg_notified_v1';
  static const int _notifiedCap = 3000;

  final PanScrapeNotifySender _sender;
  final Future<SharedPreferences> Function() _prefsProvider;

  /// 攒批窗口：窗口内新入库合并一条；满 [maxBatch] 立即发。
  final Duration window;
  final int maxBatch;

  final _pending = <String, PanScrapeNotifyItem>{};
  Timer? _timer;
  bool _flushing = false;
  Set<String>? _notified;

  /// 连续发送失败次数（成功清零），驱动退避与封顶。
  int _sendFailures = 0;

  static Future<bool> _defaultSender(List<PanScrapeNotifyItem> items) =>
      TgGroupAuth.instance.notifyScrapeIngest([
        for (final item in items) item.toJson(),
      ]);

  Future<Set<String>> _loadNotified() async {
    final cached = _notified;
    if (cached != null) return cached;
    var set = <String>{};
    try {
      final prefs = await _prefsProvider();
      final raw = prefs.getString(_kNotified);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          set = {for (final e in decoded) e.toString()};
        }
      }
    } catch (_) {
      // 账本读不到按空账走：最多多报一次，不挡刮削。
    }
    return _notified = set;
  }

  Future<void> _saveNotified() async {
    try {
      final prefs = await _prefsProvider();
      var list = (_notified ?? const <String>{}).toList();
      if (list.length > _notifiedCap) {
        list = list.sublist(list.length - _notifiedCap);
        _notified = list.toSet();
      }
      await prefs.setString(_kNotified, jsonEncode(list));
    } catch (_) {}
  }

  /// 喂一条新入库（队列刮成后调）。已报过/已在攒批里
  /// 直接丢；攒满一批立即发，否则窗口到点发。
  Future<void> offer(PanScrapeNotifyItem item) async {
    if (item.title.trim().isEmpty && item.code.trim().isEmpty) return;
    final notified = await _loadNotified();
    if (notified.contains(item.itemKey) || notified.contains(item.dedupeKey)) {
      return;
    }
    final existing = _pending[item.dedupeKey];
    _pending[item.dedupeKey] = existing == null
        ? item
        : existing.mergedWith(item);
    if (_pending.length >= maxBatch) {
      await flush();
      return;
    }
    _timer ??= Timer(window, () => unawaited(flush()));
  }

  /// 发掉攒批（窗口到点/攒满/测试直调）。发送成功才记账。
  Future<void> flush() async {
    _timer?.cancel();
    _timer = null;
    if (_flushing || _pending.isEmpty) return;
    _flushing = true;
    final batch = _pending.values.take(maxBatch).toList();
    for (final item in batch) {
      _pending.remove(item.dedupeKey);
    }
    var sent = false;
    try {
      sent = await _sender(batch);
      if (sent) {
        _sendFailures = 0;
        final notified = await _loadNotified();
        notified.addAll(batch.expand((e) => [e.itemKey, e.dedupeKey]));
        await _saveNotified();
      }
    } catch (_) {
      sent = false;
    } finally {
      _flushing = false;
    }
    if (!sent) {
      // 失败回队（D27）：与攒批中同作新条目合并，退避重试；
      // 封顶后丢弃不记账（服务端长期不可用不无限刷）。
      _sendFailures++;
      if (_sendFailures < maxSendAttempts) {
        for (final item in batch) {
          final existing = _pending[item.dedupeKey];
          _pending[item.dedupeKey] = existing == null
              ? item
              : item.mergedWith(existing);
        }
        _timer?.cancel();
        _timer = Timer(
          retryBaseDelay * _sendFailures,
          () => unawaited(flush()),
        );
        return;
      }
      _sendFailures = 0;
    }
    if (_pending.isNotEmpty) {
      _timer ??= Timer(window, () => unawaited(flush()));
    }
  }
}

/// 网盘显示名（与详情线路标注同口径，显具体网盘名）。
String panNotifyPanName(String providerId) => switch (providerId) {
  'pan115' => '115网盘',
  'pikpak' => 'PikPak网盘',
  'guangya' => '光鸭云盘',
  'telegram' => 'TG网盘',
  'quark' => '夸克网盘',
  'baidu' => '百度网盘',
  'aliyun' => '阿里云盘',
  'yun139' => '移动云盘',
  _ => '网盘',
};
