import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

/// whos.tv 取页层（一键爬取专用）。
///
/// whos.tv 直连被 Cloudflare 挡，取页走多通道兜底——与站点
/// 列表里 who's.py 蜘蛛已实证可用的同一套路（2026-12-05
/// 用户真机对照：蜘蛛能看、爬取全灭，差异就在通道数）：
/// 两个代取入口轮流试，最后直连（手机 UA，换网络环境时
/// 偶尔能直通）。任一通道取回真页面即返回；真页门槛＝
/// 长度达标且不是 Cloudflare 挑战页。
///
/// 历史教训：早先只挂第一个代取入口一条通道，该入口
/// 2026-12-03 起服务端回 502 坏掉，爬取随之全灭——不许
/// 再退回单通道。
///
/// 铁律：取页失败回 null，调用方拿到 null **绝不许写完成标记**，
/// 该页留待下轮/下次续跑——全线断点不丢页靠这一条。
abstract class WhosSourceFetcher {
  /// 取 [targetUrl] 的页面源码；失败（全部通道试完仍没取到
  /// 真页面）回 null。[minLength] 是本数据面的源码长度门槛
  /// （列表页 10000、其余页 5000，照现行脚本口径）。
  Future<String?> fetch(String targetUrl, {required int minLength});
}

/// 真浏览器兜底取页（App 侧＝离屏 WebView 会话，见
/// `WebViewSiteSession`）。纯 HTTP 通道全灭时才会用到——
/// Cloudflare 托管挑战只有真浏览器指纹过得去。
typedef WhosWebViewFetch =
    Future<String?> Function(String targetUrl, {required int minLength});

/// Termux 爬虫工具取页（2026-12-18 用户令合并进 app 爬虫）：
/// 插件市场装的 curl 工具真取页，装了才有这条通道、排在
/// 取页链最前（crawlerFetchChain 口径）；没装/取不到回
/// null 降级原多通道，不改变既有行为。
typedef WhosToolFetch =
    Future<String?> Function(String targetUrl, {required int minLength});

/// 取页失败原因分类（给界面翻中文提示用）。
enum WhosFetchFailureKind {
  /// 一次都没连上/超时：多半是本机没网或没梯子。
  network,

  /// 代取通道回了非 200（通道服务端暂时不可用）。
  badStatus,

  /// 回了 200 但源码为空/过短/是挑战页：被盾或页面异常。
  shielded,
}

class WhosFetchFailure {
  const WhosFetchFailure(this.kind, this.detail);

  final WhosFetchFailureKind kind;

  /// 中文短句（不许带服务名/英文原文，日志直接引用它）。
  final String detail;
}

/// 多通道取页实现：两个代取入口＋直连，每通道最多
/// [triesPerChannel] 次、单次超时 [timeout]、失败间隔
/// 2 秒（照 who's.py 蜘蛛 `_fetch` 的通道序与真页门槛）。
class MultiChannelWhosFetcher implements WhosSourceFetcher {
  MultiChannelWhosFetcher({
    http.Client? client,
    Future<void> Function(Duration)? sleep,
    this.timeout = const Duration(seconds: 60),
    this.triesPerChannel = 2,
    this.webViewFetch,
    this.toolFetch,
    this.channelCooldown = const Duration(minutes: 5),
  }) : _client = client ?? http.Client(),
       _sleep = sleep ?? Future.delayed;

  static const userAgent =
      'Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) '
      'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 '
      'Mobile/15E148 Safari/604.1';

  static const validatorBase = 'https://validator.nu/';
  static const w3ValidatorBase = 'https://validator.w3.org/nu/';

  final http.Client _client;
  final Future<void> Function(Duration) _sleep;
  final Duration timeout;
  final int triesPerChannel;

  /// 真浏览器兜底（可空：测试/桌面无 WebView 时不给）。
  final WhosWebViewFetch? webViewFetch;

  /// Termux 工具（curl）取页（可空：没装工具/测试时不给，
  /// 取页链与合并前完全一致）。
  final WhosToolFetch? toolFetch;

  /// 某通道连续失败后的休息时长。
  final Duration channelCooldown;

  /// 通道冷却表（host → 休息到何时）。2026-12-08 用户真机实况：
  /// 三条通道同时哑（validator.nu 502 / w3 取不到 / 直连被 CF 挡），
  /// 不给冷却就变成每页 6 次白等 + 2 秒退避，整轮爬取被拖死，
  /// 界面上只剩「第 N 次没取到」刷屏——冷却让坏通道自动让位。
  final Map<String, DateTime> _cooldownUntil = {};
  final Map<String, int> _failStreak = {};

  /// 最近一次取页失败的原因（成功后清零）。服务层据此在连续
  /// 失败时给中文提示，单个页失败不打扰。
  WhosFetchFailure? lastFailure;

  /// 每次尝试失败时的日志钩子（重试过程如实打进爬取日志：
  /// 第几次、什么错、等几秒重试——不许静默重试）。
  void Function(String message)? onAttemptLog;

  /// 拼代取请求地址（doc 参数全编码，照 quote(safe='')）。
  static String validatorUrlFor(String targetUrl) {
    return '$validatorBase?doc=${Uri.encodeComponent(targetUrl)}'
        '&showsource=yes&out=json';
  }

  static String w3ValidatorUrlFor(String targetUrl) {
    return '$w3ValidatorBase?doc=${Uri.encodeComponent(targetUrl)}'
        '&showsource=yes&out=json';
  }

  /// 真页门槛：长度达标且不是 Cloudflare 挑战页（照 who's.py
  /// 蜘蛛 `_looks_real` 的口径，长度门槛由调用方按数据面给）。
  static bool looksRealPage(String body, {required int minLength}) {
    return body.length >= minLength && !body.contains('Just a moment');
  }

  /// 通道是否在休息期。
  bool _inCooldown(String key) {
    final until = _cooldownUntil[key];
    if (until == null) return false;
    if (DateTime.now().isAfter(until)) {
      _cooldownUntil.remove(key);
      _failStreak.remove(key);
      return false;
    }
    return true;
  }

  void _noteFailure(String key) {
    final streak = (_failStreak[key] ?? 0) + 1;
    _failStreak[key] = streak;
    if (streak >= triesPerChannel) {
      _cooldownUntil[key] = DateTime.now().add(channelCooldown);
    }
  }

  @override
  Future<String?> fetch(String targetUrl, {required int minLength}) async {
    // Termux 工具通道排最前（装了 curl 才有）：真 curl 指纹
    // 直取，取到真页直接用；取不到/被盾不记失败、不冷却，
    // 降级原多通道——工具是加法，不许把原链拖坏。
    final tool = toolFetch;
    if (tool != null && !_inCooldown('curl-tool')) {
      try {
        final body = await tool(targetUrl, minLength: minLength);
        if (body != null && looksRealPage(body, minLength: minLength)) {
          lastFailure = null;
          _failStreak.remove('curl-tool');
          return body;
        }
      } catch (_) {
        // 工具通道异常＝这条哑，降级原链。
      }
      _noteFailure('curl-tool');
    }
    // 通道序与 who's.py 蜘蛛一致：代取入口一 → 代取入口二 → 直连。
    final all = <({String url, bool viaProxyJson, String key})>[
      (url: validatorUrlFor(targetUrl), viaProxyJson: true, key: 'validator.nu'),
      (
        url: w3ValidatorUrlFor(targetUrl),
        viaProxyJson: true,
        key: 'validator.w3.org',
      ),
      (
        url: targetUrl,
        viaProxyJson: false,
        key: Uri.parse(targetUrl).host,
      ),
    ];
    final live = all.where((c) => !_inCooldown(c.key)).toList();
    // 全在休息期也别干等一页都不试：留直连这一条探路，网络/挑战
    // 一恢复就能立刻发现并全员复活。
    final channels = live.isEmpty ? [all.last] : live;
    WhosFetchFailure? bestFailure;
    var attempt = 0;
    final totalAttempts = channels.length * triesPerChannel;
    for (final channel in channels) {
      for (var i = 0; i < triesPerChannel; i++) {
        attempt++;
        WhosFetchFailure? failure;
        try {
          final resp = await _client
              .get(
                Uri.parse(channel.url),
                headers: {'User-Agent': userAgent},
              )
              .timeout(timeout);
          if (resp.statusCode == 200) {
            final code = channel.viaProxyJson
                ? _extractSourceCode(resp.body)
                : resp.body;
            if (code != null && looksRealPage(code, minLength: minLength)) {
              lastFailure = null;
              _failStreak.remove(channel.key);
              _cooldownUntil.remove(channel.key);
              return code;
            }
            failure = const WhosFetchFailure(
              WhosFetchFailureKind.shielded,
              '页面被拦截或内容为空',
            );
          } else {
            failure = const WhosFetchFailure(
              WhosFetchFailureKind.badStatus,
              '取页通道暂时不可用',
            );
          }
        } catch (_) {
          failure = const WhosFetchFailure(
            WhosFetchFailureKind.network,
            '网络连不上或超时',
          );
        }
        bestFailure = _worse(bestFailure, failure);
        lastFailure = bestFailure;
        _noteFailure(channel.key);
        if (attempt < totalAttempts) {
          onAttemptLog?.call(
            '取页第 $attempt 次没取到（${failure.detail}），'
            '2 秒后换个方式再试：$targetUrl',
          );
          await _sleep(const Duration(seconds: 2));
        }
      }
    }
    // 三通道全灭：真浏览器兜底（Cloudflare 托管挑战只有浏览器过得去）。
    final browserPage = await _tryWebView(targetUrl, minLength: minLength);
    if (browserPage != null) return browserPage;
    return null;
  }

  /// 浏览器通道：慢但能过挑战，只在 HTTP 通道全灭后接手。
  Future<String?> _tryWebView(
    String targetUrl, {
    required int minLength,
  }) async {
    final fetchPage = webViewFetch;
    if (fetchPage == null || _inCooldown('webview')) return null;
    onAttemptLog?.call('取页通道都没取到，改用浏览器通道重取：$targetUrl');
    try {
      final page = await fetchPage(targetUrl, minLength: minLength);
      if (page != null && looksRealPage(page, minLength: minLength)) {
        lastFailure = null;
        _failStreak.remove('webview');
        return page;
      }
    } catch (_) {
      // 浏览器通道起不来（平台不支持/会话没就绪）＝这条也哑，
      // 照下面留断点处理，不当作页面没数据。
    }
    onAttemptLog?.call('浏览器通道也没取到，这页留到下一轮：$targetUrl');
    // 只短暂休息：下一页可能就恢复了，别把浏览器通道整体关死。
    _cooldownUntil['webview'] = DateTime.now().add(
      const Duration(seconds: 20),
    );
    return null;
  }

  /// 多通道全灭时给界面留哪条原因：被盾 > 通道不可用 >
  /// 网络问题（越靠前越接近「站那边/通道那边」的问题，
  /// 避免把通道坏了误报成用户没网）。
  static WhosFetchFailure? _worse(
    WhosFetchFailure? current,
    WhosFetchFailure next,
  ) {
    if (current == null) return next;
    int rank(WhosFetchFailureKind kind) => switch (kind) {
      WhosFetchFailureKind.shielded => 3,
      WhosFetchFailureKind.badStatus => 2,
      WhosFetchFailureKind.network => 1,
    };
    return rank(next.kind) > rank(current.kind) ? next : current;
  }

  /// 代取 JSON 里取 source.code；结构不对回 null。
  static String? _extractSourceCode(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is! Map) return null;
      final source = decoded['source'];
      if (source is! Map) return null;
      final code = source['code'];
      return code is String ? code : null;
    } catch (_) {
      return null;
    }
  }
}

/// 旧类名兼容别名（早先的单通道实现已并入多通道实现，
/// 别名只为不让外部引用断裂，勿再新增引用）。
typedef ValidatorWhosFetcher = MultiChannelWhosFetcher;
