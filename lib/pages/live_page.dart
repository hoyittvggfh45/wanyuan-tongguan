import 'dart:async';

import 'package:flutter/material.dart';

import '../services/ds_server_plugin.dart';
import '../services/file_text_picker.dart';
import '../services/live_api.dart';
import '../services/live_catchup.dart';
import '../services/live_drm.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/live_epg.dart';
import '../services/live_platform.dart';
import '../services/live_settings.dart';
import '../services/live_sleep_timer.dart';
import '../services/live_sources.dart';
import '../services/midnight_gate.dart';
import '../services/live_subscriptions.dart';
import '../services/live_store.dart';
import '../services/native_player.dart';
import '../services/playback_fallback.dart';
import '../services/player_preferences.dart';
import '../services/screen_awake.dart';
import '../services/player_display_preferences.dart';
import '../services/whos_live_bridge.dart';
import '../source_picker_sheet.dart';
import '../widgets/live_video_surface.dart';
import '../widgets/series_detail/moyi_detail_theme.dart';
import 'live_player_page.dart';
import 'live_status_panel.dart';

import 'package:fqapp/widgets/xp/xp_dialog.dart';

import '../widgets/xp/xp_window_kit.dart';

/// 直播页：对齐魔蚁定版 live_screen.dart 的结构与做法。
///
/// 布局：上半内嵌播放器（横屏流 16:9、竖屏流舞台加高放大画面，
/// 叠点播同款触控层：顶栏频道名/收藏/睡眠/旋转/全屏，中部
/// 上一频道/播放暂停/下一频道，底栏倍速/线路/静音/铺满/刷新/
/// 全屏；点画面显隐触控层、双击播放暂停、上下滑切频道，
/// 3 秒无操作自动隐藏，暂停时常显）/
/// 下半面板：60 高瘦信息行（左预览槽 + 正在/即将两行 + 52 宽
/// 切源钮）+ 分组/频道/线路三列同滚胶囊网格；导入「+」悬浮在
/// 线路列最后一条线路下方右侧（独立层，列表滚动不动它）。
/// 换源不走横向 chips，走信息行切源钮
/// 弹出的分组选择框（平台源 / 导入源）。
/// 内嵌播放与全屏播放各用一个 NativePlayer：进全屏前先暂停内嵌，
/// 回来再续播，避免两个播放器同时出声。
/// 切到底部别的 tab 时内嵌暂停（LazyIndexedStack 下本页常驻，
/// 靠 TickerMode 判断本 tab 是否可见），切回来再续播。
/// 收藏与睡眠定时是最小本地版：收藏走 SharedPreferences
///（live_store.dart），睡眠定时走纯 Dart 计时器
///（live_sleep_timer.dart），都不依赖账号。
/// 记忆播放（2026-12-27 用户令）：上次选的直播源/分组/
/// 频道/线路落盘（live_store.dart 的 LiveLastSelection），
/// 下次进直播区自动恢复选中并起播；自动回落不写记忆。
class LivePage extends StatefulWidget {
  const LivePage({super.key});

  @override
  State<LivePage> createState() => _LivePageState();
}

/// 测试注入：非空时直播页用它代替真实的分类拉取（验首屏看门狗
/// 在慢源/挂死源下能结束加载并落报错态）。生产路径始终为 null。
@visibleForTesting
Future<List<LivePlatform>> Function(LiveSource source)?
livePlatformsFetcherForTest;

/// 测试注入：非空时 _loadChannels 用它代替真实的频道拉取
/// （验三列网格 / 线路切换 / DRM 明示卡这类要指定频道数据的
/// 场景）。生产路径始终为 null。
@visibleForTesting
Future<List<LiveChannel>> Function(LiveSource source, LivePlatform platform)?
liveChannelsFetcherForTest;

/// 测试注入：非空时节目单用它代替 LiveEpgService.loadForSource
/// （验信息行 now/next 显示真节目名的场景）。生产路径始终为 null。
@visibleForTesting
Future<LiveEpgGuide> Function(LiveSource source)? liveEpgLoaderForTest;

/// 测试注入：非空时线路下方悬浮「+」的本地文件导入用它代替真实的
/// file_selector 选文件（返回值同 pickTextFile：文件名 + 全文，
/// null 表示用户取消）。生产路径始终为 null。
@visibleForTesting
Future<({String name, String content})?> Function()? liveLocalFilePickerForTest;

/// 错误文案去英文前缀：StateError.toString() 带 'Bad state: '，
/// 用户面只显中文原因。
String liveCleanError(Object error) {
  final text = error.toString();
  return text.startsWith('Bad state: ') ? text.substring(11) : text;
}

class _LivePageState extends State<LivePage> {
  static const _favouritesId = '__favourites';
  static const _pageSize = 60;

  /// 首屏链看门狗：分类 / 频道 / 列表任一步超过 20 秒没有返回，
  /// 就结束加载落报错态（可重试），绝不永久「载入中…」
  /// （2026-11-26 诊断第 3 条；单步更细的超时在桥层/平台层：
  /// 平台通道 ≤5 秒、单次库查询 ≤10 秒）。
  static const _loadWatchdogLimit = Duration(seconds: 20);

  /// 起播停滞看门狗：buffering / 等首帧超过 15 秒给报错卡（带
  /// 重试），不无限转圈（诊断第 8 条）。
  static const _bufferStallLimit = Duration(seconds: 15);

  /// 多槽订阅（导入源）：订阅机件是唯一数据源，这里只镜像一份
  /// 给选源弹窗与 _loadSource 查表；增删都走 LiveSubscriptionStore。
  List<LiveSubscription> _subscriptions = const [];
  String? _importError;

  LiveSubscription? _subscriptionFor(String sourceId) {
    for (final sub in _subscriptions) {
      if (sub.sourceId == sourceId) return sub;
    }
    return null;
  }

  void _subscriptionsChanged() {
    if (!mounted) return;
    setState(() => _subscriptions = LiveSubscriptionStore.instance.items);
    // 服务后来起来/地址变更/快照补上时自愈重载：停在
    // 空黑页等多久都不出频道是 IPTV 黑屏定根之一。
    if (!_loading &&
        _channels.isEmpty &&
        _allChannels.isEmpty &&
        _subscriptionFor(_source.id) != null) {
      unawaited(_loadSource(_source));
    }
  }

  /// 默认源加载是否已经启动过（进页立即启动，不再等导入频道
  /// 前置门；境界刚解锁时由监听补启动一次）。
  bool _sourceLoadStarted = false;

  /// 起播停滞看门狗计时器（arm/disarm 见 _subscribe / _loadInline）。
  Timer? _bufferWatchdog;
  Timer? _audioAssuranceTimer;
  bool _audioReloaded = false;

  final _store = LiveStore.instance;
  final _sleepTimer = LiveSleepTimer.instance;

  // 默认源不是内置片库：片库是 44.9 万行大库，进页压它当首源时
  // 开库 + 全表聚合的串行链任何一步慢/挂就永久「载入中…」。
  // 默认落登记表第一个真正的直播源（秀果），片库留给用户点选。
  LiveSource _source = LiveSources.defaultSource;
  List<LivePlatform> _platforms = const [];
  String _group = '';
  List<LiveChannel> _allChannels = const [];
  List<LiveChannel> _channels = const [];
  int _page = 1;
  bool _hasMore = false;

  /// 内置片库（whoslib://）远端是否还有页：本地表滑到底且它为真时
  /// 续载下一页；m3u 源整表一次拉回，它恒为 false。
  bool _whosLibHasMore = false;

  /// 内置片库正在续载远端下一页：滚动通知连续触发时只发一次，
  /// 否则同一页会重复追加（_whosLibNextPage 在回来前不变）。
  bool _whosLibAppending = false;

  /// 内置片库下一页页码：已加载条数 / 每页 120 条 + 1。
  int get _whosLibNextPage => _allChannels.length ~/ whosLibPageSize + 1;

  /// api 型源（bilibili/半糖直播）远端是否还有页：每页 30 条，
  /// 满页即可能有下一页，滑到底续载（2026-12-20 半糖内置：
  /// 此前 api 源只拉第 1 页，房间再多也看不到）。
  bool _apiHasMore = false;
  bool _apiAppending = false;
  int _apiNextPage = 2;
  ({String group, List<LiveChannel> channels})? _lastGood;
  int _index = 0;

  /// 记忆播放（2026-12-27 用户令上次打开的直播源下次自动
  /// 记忆）：[_lastSelection] 是落盘的上次选择镜像（进页读到、
  /// 用户真选源/分组/频道/线路时更新并落盘）；[_restoreTarget]
  /// 是本次进页/重载待恢复的那一份，频道表到手后对频道、
  /// 起播即消费。自动回落（默认源/本地清单兜底、关 18 切源、
  /// 删源回落）起播不写记忆，用户没选过的源不许顶掉他上次
  /// 选的源；只有当前源正是记着的源时，自动起播才顺带把
  /// 实际播的频道/分组/线路补进记忆。
  LiveLastSelection? _lastSelection;
  LiveLastSelection? _restoreTarget;

  /// 恢复分组为空被自动切到别的分组起播时，本次自动起播
  /// 不补写记忆（记着的分组只是暂时没频道，不许被别的
  /// 分组顶掉）；消费一次即清。
  bool _suppressAutoplayRemember = false;

  /// 频道三列网格滚动：恢复到靠后的频道时滚到选中行可见；
  /// 切源/切分组回顶部（与无 controller 时的观感一致）。
  final ScrollController _gridScroll = ScrollController();

  bool _loading = false;
  String? _error;
  int _loadGeneration = 0;

  NativePlayer? _player;
  List<StreamSubscription<dynamic>> _subs = [];
  int _playerGeneration = 0;
  bool _initVideo = true;
  String? _playerError;

  /// 当前报错是不是 DRM 明示（带加密、当前播放器无法解密）：
  /// 是的话报错卡不给「重新连接」这类无效入口。
  bool _playerErrorDrm = false;

  /// 内嵌播放当前线路（频道 urls 的下标）：三列网格的线路列
  /// 点按切换；切频道时回 0。进全屏时经 startRoute 传给全屏页。
  int _route = 0;
  final Set<int> _triedRoutes = <int>{};

  /// 触控层（点播同款）：点画面显隐、3 秒无操作自动隐藏；
  /// 暂停时常显（中央播放钮不能藏，用户 2026-12-15 令直播
  /// 加上点播那套触控按钮）。
  bool _controlsVisible = true;
  Timer? _controlsHideTimer;
  bool _playing = false;
  final String _screenAwakeOwner = ScreenAwake.owner('live-inline');

  /// 倍速/静音/铺满：切频道新建播放器时带过去，不重置。
  double _rate = 1;
  bool _muted = false;
  bool _fillScreen = false;

  /// 当前源的节目单（源带 epg 地址时才拉）：拉到后信息行改用
  /// 真节目名（now/next），拉不到/对不上台回落频道标题口径。
  LiveEpgGuide? _epgGuide;
  String _epgUrl = '';

  /// 节目单到手后每分钟重算一次正在播/即将播（节目到点切换时
  /// 信息行要跟上）；没有节目单时不启这个计时器。
  Timer? _epgTick;

  bool _tabVisible = true;
  bool _fullscreenOpened = false;

  LiveChannel? get _channel => _channels.isEmpty
      ? null
      : _channels[_index.clamp(0, _channels.length - 1)];

  List<({String id, String name, int count})> get _entries => [
    (id: _favouritesId, name: '收藏', count: _store.favourites.length),
    for (final platform in _platforms)
      (id: platform.id, name: platform.name, count: platform.count),
  ];

  String _numberFor(int index, LiveChannel channel) => channel.number.isEmpty
      ? (index + 1).toString().padLeft(3, '0')
      : channel.number;

  void _pauseInline() {
    unawaited(_player?.pause());
  }

  // 睡眠定时到期时调的暂停动作：存成字段，dispose 时按身份比对清掉。
  late final VoidCallback _pauseInlineHandler = _pauseInline;

  @override
  void initState() {
    super.initState();
    _store.addListener(_storeChanged);
    _sleepTimer.addListener(_sleepChanged);
    _sleepTimer.pausePlayback = _pauseInlineHandler;
    LiveSubscriptionStore.instance.addListener(_subscriptionsChanged);
    MidnightGate.activated.addListener(_onAdultGateChanged);
    // 进页先读门控落盘值：启动链把 load 延后与站点库装载
    // 同程，覆盖装首进直播时 activated 仍是默认关，成人
    // 内置源整表被藏。ensureLoaded 读到后经监听刷新恢复。
    unawaited(MidnightGate.ensureLoaded());
    unawaited(_store.load());
    // 睡眠定时默认时长：设置里配了默认档，进直播自动起算
    //（计时器已在跑时不重置，见 live_settings.dart）。
    unawaited(applyLiveSleepDefault());
    // 记忆播放：先读上次选择再决定首源（读 prefs 很快，
    // 不挡首屏观感），记着的源还在（内置表/订阅表查得到）
    // 就直接恢复它并对频道起播；没记过/源已不在才走默认源
    // 立即启动的原路。订阅列表就绪后只合并进源列表
    // （_pickSource 读 _subscriptions），不再挡首屏。订阅
    // 机件首次 load 时顺带把老单槽导入迁成一条订阅。
    _sourceLoadStarted = true;
    unawaited(_bootstrapInitialSource());
    // 直播源内置常驻：先抽随包 27 源（不依赖站点库/市场安装），
    // 抽完若当前只是原生兜底源（哔哩哔哩）切到内置默认源。
    unawaited(() async {
      // 进页强制复验（覆盖装首进）：普通 ensure 会被启动
      // 那程的 30 秒节流/残缺结果钉住，用户停在直播页
      // 就一直没源。force 绕节流并验落盘频道内容。
      await LiveSources.ensureBuiltinLoaded(force: true);
      if (!mounted) return;
      if (_source.id == 'bilibili' &&
          LiveSources.defaultSource.id != 'bilibili' &&
          _lastSelection?.sourceId != 'bilibili') {
        // 用户上次选的正是哔哩哔哩时不许抽齐后把他顶回
        // 默认源（记忆播放）；没记过才走原兜底切换。
        unawaited(_loadSource(LiveSources.defaultSource, autoFallback: true));
      } else if (_channels.isEmpty) {
        // 当前源可能是导入合集前站点库组装的同 id 源，导入
        // 后其代码文件/端点已被插件库覆盖或清掉，频道恒空
        // （直播被合集屏蔽表象之一）。随包内置同 id 源抽齐
        // 后换它重载，内置常驻不被插件覆盖；正在加载的旧
        // 源由 _loadSource 世代号作废。
        final builtinSameId = LiveSources.byId(_source.id);
        if (builtinSameId != null &&
            !identical(builtinSameId, _source) &&
            LiveSources.assetBuiltin.any((s) => s.id == _source.id)) {
          unawaited(_loadSource(builtinSameId, autoFallback: true));
        } else if (!_loading && _initialSourceDecided) {
          unawaited(_loadSource(_source, autoFallback: true));
        }
      }
    }());
    LiveSubscriptionStore.instance.load().then((subs) {
      if (!mounted) return;
      setState(() => _subscriptions = subs);
      // 当前正在看的源是订阅源且当时还没数据时，顺手补拉一次。
      if (_initialSourceDecided &&
          _subscriptionFor(_source.id) != null &&
          _channels.isEmpty &&
          !_loading) {
        unawaited(_loadSource(_source));
      }
    });
  }

  /// 首源是否已定（记忆读完并已起载）：内置抽取/订阅就绪
  /// 的自愈重载要等它，免得记忆还没读到就先把默认源起播、
  /// 又把记着的源顶掉。
  bool _initialSourceDecided = false;

  /// 进页首源：读上次选择，记着的源查得到就恢复它（分组/
  /// 频道/线路在频道表到手时对，见 _consumeRestoreIndex），
  /// 查不到（源已删/表已换）或没记过走默认源。恢复载入带
  /// autoFallback：记着的源这次不通时回落本地清单先出画，
  /// 记忆不被回落顶掉，下次进页仍先试记着的源。
  Future<void> _bootstrapInitialSource() async {
    final last = await _store.loadLastSelection();
    if (!mounted) return;
    // 记忆读到前用户已自己选了源/频道（_remember 已写
    // 镜像）：以用户刚选的为准，不再拿旧记忆顶掉他。
    if (_lastSelection != null) {
      _initialSourceDecided = true;
      return;
    }
    _lastSelection = last;
    LiveSource? remembered;
    if (last != null) {
      remembered = LiveSources.byId(last.sourceId);
      if (remembered == null) {
        // 订阅源要等订阅表读完才组得出源对象；读盘很快，
        // 且只在记着的是导入源时才等这一程。
        final subs = await LiveSubscriptionStore.instance.load();
        if (!mounted) return;
        if (_lastSelection != last) {
          _initialSourceDecided = true;
          return;
        }
        setState(() => _subscriptions = subs);
        final sub = _subscriptionFor(last.sourceId);
        if (sub != null) remembered = liveSourceForSubscription(sub);
      }
    }
    _initialSourceDecided = true;
    if (remembered != null && last != null) {
      _restoreTarget = last;
      unawaited(_loadSource(remembered, autoFallback: true));
    } else {
      unawaited(_loadSource(_source, autoFallback: true));
    }
  }

  /// 写记忆：更新镜像并落盘。只在用户真选源/分组/频道/
  /// 线路（及记着的源自动起播补频道）时调，自动回落不调。
  void _remember(LiveLastSelection selection) {
    _lastSelection = selection;
    unawaited(_store.saveLastSelection(selection));
  }

  /// 记当前起播的频道（含源/分组/线路）；收藏视图里记
  /// 频道自己的源与分组，见 LiveLastSelection.forPlayback。
  void _rememberChannel(LiveChannel channel, int route) {
    _remember(
      LiveLastSelection.forPlayback(
        sourceId: _source.id,
        groupId: _group == _favouritesId ? '' : _group,
        channel: channel,
        route: route,
        fromFavourites: _group == _favouritesId,
      ),
    );
  }

  /// 自动起播（切源/切分组/恢复后第一条或对上的那条）补
  /// 记忆：仅当当前源正是记着的源才写——默认源首开、回落
  /// 本地清单、关 18 切源这类用户没选的起播不顶掉记忆。
  void _rememberAutoplay(LiveChannel channel, int route) {
    if (_suppressAutoplayRemember) {
      _suppressAutoplayRemember = false;
      return;
    }
    if (_lastSelection?.sourceId != _source.id) return;
    _rememberChannel(channel, route);
  }

  /// 频道表到手时消费待恢复选择：源对上才对频道，对上回
  /// (下标, 线路)，对不上/没待恢复回 null（调用方起播
  /// 第一条）。消费后清掉，同一份记忆不在后续切分组时
  /// 反复把用户拽回旧频道。记着的频道这次不在表里（主播
  /// 下播/频道下架）时压住本次自动起播补写：先播第一条
  /// 出画，记忆仍留着那个频道，下次它回来还能恢复；用户
  /// 自己再选频道/分组/源才覆盖。只记了源没记频道时不压，
  /// 自动起播的第一条顺带补进记忆。
  ({int index, int route})? _consumeRestoreIndex(List<LiveChannel> channels) {
    final target = _restoreTarget;
    if (target == null || target.sourceId != _source.id) return null;
    _restoreTarget = null;
    final index = target.matchIndex(channels);
    if (index < 0) {
      if (target.hasChannel) _suppressAutoplayRemember = true;
      return null;
    }
    return (index: index, route: target.route);
  }

  /// 网格滚到某行（恢复选中频道可见）或回顶部（切源/分组）。
  /// 行高 42＝格高 38＋上下 padding 各 2，与 _grid 同口径。
  void _scrollGridToRow(int row) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_gridScroll.hasClients) return;
      final max = _gridScroll.position.maxScrollExtent;
      _gridScroll.jumpTo((row * 42.0).clamp(0.0, max));
    });
  }

  /// 收藏频道可见表（B7）：没开 18 时，来自成人内置源/
  /// 成人订阅的收藏频道不显示（收藏本身不删，开 18 恢复）。
  List<LiveChannel> get _visibleFavourites {
    if (MidnightGate.activated.value) return _store.favourites;
    final adultIds = <String>{
      for (final source in LiveSources.builtin)
        if (source.adult) source.id,
      for (final sub in _subscriptions)
        if (sub.adult) sub.sourceId,
    };
    return [
      for (final channel in _store.favourites)
        if (!adultIds.contains(channel.sourceId)) channel,
    ];
  }

  void _storeChanged() {
    if (!mounted) return;
    // 只同步列表内容，不重建播放，否则刚点开的频道会被重置回第一条。
    setState(() {
      if (_group == _favouritesId) _channels = _visibleFavourites;
    });
  }

  void _sleepChanged() {
    if (mounted) setState(() {});
  }

  /// 18 开关变化（B7）：关掉时当前源是成人源（内置成人
  /// 合集/成人订阅）立即切到可见默认源，不许成人频道继续
  /// 挂着播；收藏表同步刷新。开 18 不擅自切源。
  void _onAdultGateChanged() {
    if (!mounted) return;
    if (MidnightGate.activated.value) {
      // 门控落盘值延后读到（覆盖装首启进直播页时 activated
      // 还是默认关）：成人内置源此前被整表藏掉只剩哔哩哔哩，
      // 开启到达必须刷新可见表并切回内置默认源，不许停在
      // 「直播源没了」状态等用户重进页面。
      setState(() {});
      if (_source.id == 'bilibili' &&
          LiveSources.defaultSource.id != 'bilibili' &&
          _lastSelection?.sourceId != 'bilibili') {
        // 记着的源正是哔哩哔哩时开 18 不擅自切走（记忆播放）。
        unawaited(_loadSource(LiveSources.defaultSource, autoFallback: true));
      }
      return;
    }
    final sub = _subscriptionFor(_source.id);
    if (_source.adult || (sub?.adult ?? false)) {
      unawaited(_loadSource(LiveSources.defaultSource, autoFallback: true));
    } else if (_group == _favouritesId) {
      setState(() => _channels = _visibleFavourites);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = TickerMode.valuesOf(context).enabled;
    if (visible == _tabVisible) return;
    _tabVisible = visible;
    if (!visible) {
      unawaited(_player?.pause());
    } else {
      _sleepTimer.pausePlayback = _pauseInlineHandler;
      // 切回直播页自愈：装完插件回来内置源不许消失——强制
      // 复验抽齐与落盘文件，当前源频道空/报错时换同 id
      // 内置源或默认内置源重载（页保活 initState 只跑一次，
      // 此前装插件后回来没人再验）。
      unawaited(_recoverBuiltinOnVisible());
      if (!_fullscreenOpened) {
        _resumeInline();
      }
    }
  }

  Future<void> _recoverBuiltinOnVisible() async {
    // 切回直播页重置默认源回落额度：此前整场只试一次，
    // 首次回落用掉后默认源再不通就整页空（全区检查）。
    _fallbackTried = false;
    await LiveSources.ensureBuiltinLoaded(force: true);
    if (!mounted || _loading) return;
    if (_channels.isNotEmpty && _error == null) return;
    final fallback =
        _source.id == LiveSources.defaultSource.id || _source.id == 'bilibili';
    final sameId = LiveSources.byId(_source.id);
    if (sameId != null && !identical(sameId, _source)) {
      unawaited(_loadSource(sameId, autoFallback: fallback));
    } else if (_source.id == 'bilibili' &&
        LiveSources.defaultSource.id != 'bilibili' &&
        _lastSelection?.sourceId != 'bilibili') {
      // 记着的源正是哔哩哔哩时切回页自愈只重载它本身，
      // 不切默认源（记忆播放）；落到下面 _channels.isEmpty
      // 分支重载当前源。
      unawaited(_loadSource(LiveSources.defaultSource, autoFallback: true));
    } else if (_channels.isEmpty) {
      unawaited(_loadSource(_source, autoFallback: fallback));
    }
  }

  void _resumeInline() {
    if (_channels.isEmpty) return;
    if (_sleepTimer.sleepPaused) return;
    if (_player == null || _playerError != null) {
      unawaited(_loadInline(_index));
    } else {
      unawaited(_player?.play());
    }
  }

  @override
  void dispose() {
    _store.removeListener(_storeChanged);
    LiveSubscriptionStore.instance.removeListener(_subscriptionsChanged);
    MidnightGate.activated.removeListener(_onAdultGateChanged);
    _sleepTimer.removeListener(_sleepChanged);
    if (_sleepTimer.pausePlayback == _pauseInlineHandler) {
      _sleepTimer.pausePlayback = null;
    }
    _epgTick?.cancel();
    _controlsHideTimer?.cancel();
    _gridScroll.dispose();
    unawaited(ScreenAwake.set(_screenAwakeOwner, false));
    _teardownPlayer();
    super.dispose();
  }

  /// 导入失败文案：剥掉异常类型前缀，只留机件里写好的人话
  ///（订阅拉取失败 / 内容为空 / 未解析到任何频道等，各说各的）。
  static String _importErrorText(Object error) {
    var text = error.toString();
    for (final prefix in const [
      'StateError: ',
      'FormatException: ',
      'Bad state: ',
    ]) {
      if (text.startsWith(prefix)) text = text.substring(prefix.length);
    }
    return text;
  }

  /// 线路下方悬浮「+」的导入菜单：两路——导入本地文件 / 添加远程
  /// 链接。两路都走订阅机件落盘，成功自动切到新源。
  Future<void> _showImportMenu() async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: moyiSheetFillNow,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              key: const ValueKey('live-import-local'),
              leading: Icon(Icons.folder_open_rounded, color: moyiMutedOnDark),
              title: const Text(
                '导入本地文件',
                style: TextStyle(color: Colors.white),
              ),
              subtitle: Text(
                '选择 m3u / m3u8 / txt 播放列表文件',
                style: TextStyle(color: moyiMutedOnDark),
              ),
              onTap: () => Navigator.pop(sheetContext, 'local'),
            ),
            ListTile(
              key: const ValueKey('live-import-remote'),
              leading: Icon(Icons.link_rounded, color: moyiMutedOnDark),
              title: const Text(
                '添加远程链接',
                style: TextStyle(color: Colors.white),
              ),
              subtitle: Text(
                '粘贴 m3u / txt 订阅地址，刷新时自动重拉',
                style: TextStyle(color: moyiMutedOnDark),
              ),
              onTap: () => Navigator.pop(sheetContext, 'remote'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || choice == null) return;
    if (choice == 'local') {
      await _importLocalFile();
    } else {
      await _importDialog();
    }
  }

  /// 导入本地文件：走修仙版已有的 file_selector（pickTextFile，
  /// 不引新依赖）选 m3u/m3u8/txt，读全文 → 订阅机件按扩展名/
  /// 内容选解析器验真落盘 → 自动切到该源。选文件/读文件失败、
  /// 内容不是播放列表、解析 0 频道各有各自的报错，不吞错。
  Future<void> _importLocalFile() async {
    ({String name, String content})? picked;
    try {
      final picker = liveLocalFilePickerForTest;
      // 不按扩展名过滤：txt/m3u 从 TG/微信下载下来 MIME 常对不上，
      // 过滤会整片灰掉选不中（2026-12-22 反馈无法导入 txt）。
      // 选完按内容解析校验，错文件照样报错。
      picked = picker != null
          ? await picker()
          : await pickTextFileUnfiltered(label: '直播列表');
    } catch (error) {
      if (mounted) {
        setState(() => _importError = '文件读不到：${_importErrorText(error)}');
      }
      return;
    }
    if (picked == null || !mounted) return;
    try {
      final name = picked.name.replaceAll(
        RegExp(r'\.(m3u8?|txt)$', caseSensitive: false),
        '',
      );
      final sub = await LiveSubscriptionStore.instance.addLocal(
        name: name,
        content: picked.content,
        fileName: picked.name,
      );
      if (!mounted) return;
      setState(() => _importError = null);
      // 导入成功自动切到新源即用户选了它：记为上次源，
      // 频道到手自动起播时再补频道（_rememberAutoplay）。
      _remember(LiveLastSelection(sourceId: sub.sourceId));
      unawaited(_loadSource(liveSourceForSubscription(sub)));
    } catch (error) {
      if (mounted) setState(() => _importError = _importErrorText(error));
    }
  }

  /// 添加远程链接：粘贴地址 → 订阅机件拉取/解析/落盘 →
  /// 自动切到该源。失败原因（地址无效/拉不到/解析 0 频道）
  /// 由机件按格式给出，显示在面板的导入报错行。
  Future<void> _importDialog() async {
    final controller = TextEditingController();
    final url = await showDialog<String>(
      context: context,
      builder: (dialogContext) => XpAlertDialog(
        title: const Text('添加远程链接'),
        content: TextField(
          controller: controller,
          decoration: InputDecoration(
            labelText: '订阅地址',
            hintText: 'https://…/playlist.m3u',
            enabledBorder: UnderlineInputBorder(
              borderSide: BorderSide(color: XpPalette.panelBorder),
            ),
            focusedBorder: UnderlineInputBorder(
              borderSide: BorderSide(color: moyiPurple),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, controller.text),
            child: const Text('导入'),
          ),
        ],
      ),
    );
    if (url == null || url.trim().isEmpty || !mounted) return;
    try {
      final sub = await LiveSubscriptionStore.instance.addRemote(url);
      if (!mounted) return;
      setState(() => _importError = null);
      // 导入成功自动切到新源即用户选了它：记为上次源，
      // 频道到手自动起播时再补频道（_rememberAutoplay）。
      _remember(LiveLastSelection(sourceId: sub.sourceId));
      unawaited(_loadSource(liveSourceForSubscription(sub)));
    } catch (error) {
      if (mounted) setState(() => _importError = _importErrorText(error));
    }
  }

  /// 首屏链看门狗 + 耗时日志：[step] 超过 20 秒没返回就抛
  /// TimeoutException，上层 catch 落报错态并结束 _loading——链上
  /// 任何一步慢/挂都不许让页面永久停在「载入中…」。每步耗时打
  /// 日志（源名 / 步骤 / 毫秒），手机侧再卡能直接从日志定步。
  Future<T> _guardedStep<T>(String step, Future<T> future) async {
    final watch = Stopwatch()..start();
    try {
      final result = await future.timeout(
        _loadWatchdogLimit,
        onTimeout: () =>
            throw TimeoutException('直播加载超时：$step 超过 20 秒没有返回，请点「重试」'),
      );
      debugPrint(
        '[直播耗时] 源=${_source.name} 步骤=$step '
        '耗时=${watch.elapsedMilliseconds}ms',
      );
      return result;
    } catch (error) {
      debugPrint(
        '[直播耗时] 源=${_source.name} 步骤=$step '
        '失败(${watch.elapsedMilliseconds}ms)：$error',
      );
      rethrow;
    }
  }

  /// 当前源带节目单地址时把节目单跟上：切源走 _loadSource 时
  /// 在这里按地址比对——地址没变不重拉，变了就换一份；源没给
  /// 地址就清掉旧节目单，信息行回落频道标题口径。异步加载，
  /// 不挡播放与列表，到手后 setState 补显示。
  void _syncEpgForSource(LiveSource source) {
    final loader = liveEpgLoaderForTest;
    var url = source.epg.trim();
    // epg-tool 服务消费端：源没带节目单地址时回落本机
    // EPG 服务 XMLTV（市场装完写 prefs live_epg_url=
    // http://127.0.0.1:5678/t.xml）。
    if (url.isEmpty) {
      unawaited(
        // 先拉起 epg-tool 再读地址：autoStart 失败/服务中途
        // 死掉/自动换口后，节目单不指死端口。
        DsServerPluginStore.instance
            .ensureRunning('epg-tool')
            .then((_) => SharedPreferences.getInstance())
            .then((prefs) {
              final local = (prefs.getString('live_epg_url') ?? '').trim();
              if (local.isEmpty || !mounted || _source.id != source.id) return;
              if (_epgUrl == local) return;
              _epgUrl = local;
              unawaited(
                _loadEpgGuide(
                  LiveSource(
                    id: source.id,
                    name: source.name,
                    description: source.description,
                    protocol: source.protocol,
                    endpoints: source.endpoints,
                    script: source.script,
                    headers: source.headers,
                    epg: local,
                    proxies: source.proxies,
                    group: source.group,
                    adult: source.adult,
                    builtin: source.builtin,
                    enabled: source.enabled,
                  ),
                  liveEpgLoaderForTest,
                ),
              );
            }),
      );
    }
    if (loader == null && url == _epgUrl) return;
    _epgUrl = url;
    _epgGuide = null;
    _epgTick?.cancel();
    _epgTick = null;
    if (loader == null && url.isEmpty) return;
    unawaited(_loadEpgGuide(source, loader));
  }

  Future<void> _loadEpgGuide(
    LiveSource source,
    Future<LiveEpgGuide> Function(LiveSource source)? loader,
  ) async {
    try {
      final guide = loader != null
          ? await loader(source)
          : await LiveEpgService.instance.loadForSource(source);
      if (!mounted || _source.id != source.id) return;
      setState(() => _epgGuide = guide);
      _epgTick ??= Timer.periodic(const Duration(minutes: 1), (_) {
        if (mounted && _epgGuide != null) setState(() {});
      });
    } catch (_) {
      // 节目单是增强项：拉不到就不显示节目名，不打扰用户。
    }
  }

  /// 默认源加载失败/0 频道时回落到随包本地清单源：
  /// 默认源是远程平台源（秀果），其接口对个别用户不通时
  /// 直播页整页空/报错，看起来就是「没有直播」，而本地
  /// m3u 内置源频道现成。只对进页默认链启用（用户自己
  /// 选的源失败照常报错、不擅自换源），回落只试一次。
  bool _fallbackTried = false;

  bool _maybeFallbackToLocalBuiltin(LiveSource failed) {
    if (_fallbackTried || !mounted) return false;
    for (final candidate in LiveSources.visibleBuiltin()) {
      if (candidate.id == failed.id ||
          candidate.protocol != LiveProtocol.list ||
          !(candidate.endpoint.startsWith('/') ||
              candidate.endpoint.startsWith(bundledLiveScheme))) {
        continue;
      }
      _fallbackTried = true;
      unawaited(_loadSource(candidate));
      return true;
    }
    return false;
  }

  Future<void> _loadSource(
    LiveSource source, {
    bool autoFallback = false,
  }) async {
    // 重载记着的源（切回页自愈/同 id 内置换载/订阅补拉/
    // 回落正好落回记着的源）时重新武装频道恢复，不许重载
    // 把正在记的频道重置回第一条。用户新选的源在选源处已
    // 先写源级记忆（无频道），不会误武装旧频道。
    if (_restoreTarget == null &&
        _lastSelection?.sourceId == source.id &&
        (_lastSelection?.hasChannel ?? false)) {
      _restoreTarget = _lastSelection;
    }
    if (_restoreTarget == null) _scrollGridToRow(0);
    _syncEpgForSource(source);
    final generation = ++_loadGeneration;
    await _teardownPlayer();
    if (!mounted || generation != _loadGeneration) return;
    setState(() {
      _source = source;
      _loading = true;
      _error = null;
      _platforms = const [];
      _group = '';
      _allChannels = const [];
      _channels = const [];
      _page = 1;
      _hasMore = false;
      _whosLibHasMore = false;
      _whosLibAppending = false;
      _apiHasMore = false;
      _apiAppending = false;
      _apiNextPage = 2;
      _lastGood = null;
      _index = 0;
      _route = 0;
      _playerError = null;
      _playerErrorDrm = false;
      _initVideo = true;
    });
    try {
      // 内置片库（whoslib://）不走 m3u 整表：库里 34 万部一次拉不完，
      // 按魔蚁走分类 + 按页取频道（见 whos_live_bridge.dart）。
      if (source.endpoint.startsWith(whosLibScheme)) {
        await _loadPlatforms(generation: generation);
        return;
      }
      if (source.protocol == LiveProtocol.list) {
        var sub = _subscriptionFor(source.id);
        final isLocalIptv =
            sub != null &&
            (sub.id.contains('iptv') ||
                sub.url.contains('127.0.0.1') && sub.url.contains('iptv') ||
                sub.id == 'musetv_iptv_service');
        if (isLocalIptv) {
          // IPTV 黑屏定根：直播页此前从不拉起 iptv 服务，
          // 快照被清/服务没起就空黑页。进页先拉起已装
          // iptv 服务（id 包含认），成功后地址已同步，
          // 再重拉频道表（本机拉取便宜，频道 URL 端口
          // 跟实际口走）。
          try {
            final servers = await DsServerPluginStore.instance.installed();
            for (final info in servers.values) {
              if (info.id.toLowerCase().contains('iptv')) {
                await DsServerPluginStore.instance.ensureRunning(info.id);
              }
            }
          } catch (_) {}
          sub = _subscriptionFor(source.id) ?? sub;
        }
        if (sub != null &&
            sub.isUrl &&
            (sub.content.trim().isEmpty || isLocalIptv)) {
          // 市场装的远程直播源只登记地址，首次打开现拉频道表；
          // 本机 iptv 每次进页重拉。失败不静默吞成空黑页：
          // 有旧快照用旧的，没有就落错误卡带重试。
          try {
            sub = await LiveSubscriptionStore.instance.refreshRemote(sub);
          } catch (e) {
            if ((sub?.content.trim().isEmpty ?? true) && !autoFallback) {
              if (!mounted || generation != _loadGeneration) return;
              setState(() {
                _loading = false;
                _error = '直播源拉取失败：$e';
              });
              return;
            }
          }
        }
        final channels = sub != null
            ? LiveSubscriptionStore.instance.channelsFor(sub)
            : await _guardedStep(
                '拉频道表',
                LiveSources.loadBuiltinListChannels(source),
              );
        if (!mounted || generation != _loadGeneration) return;
        // 记忆恢复：记着的频道在表里就起播它（线路一并），
        // 靠后时先把分页展开到它所在页、网格滚到选中行；
        // 对不上起播第一条（记忆保留，见 _consumeRestoreIndex）。
        final restore = _consumeRestoreIndex(channels);
        final startIndex = restore?.index ?? 0;
        setState(() {
          _allChannels = channels;
          _page = startIndex ~/ _pageSize + 1;
          _loading = false;
        });
        _applyPage();
        if (channels.isNotEmpty) {
          final route = (restore?.route ?? 0).clamp(
            0,
            channels[startIndex].urls.length - 1,
          );
          unawaited(_loadInline(startIndex, route: route));
          _rememberAutoplay(channels[startIndex], route);
          _scrollGridToRow(startIndex);
        } else if (autoFallback) {
          _maybeFallbackToLocalBuiltin(source);
        }
        return;
      }
      await _loadPlatforms(generation: generation);
      if (!mounted || generation != _loadGeneration) return;
      if (autoFallback && _channels.isEmpty && !_loading) {
        _maybeFallbackToLocalBuiltin(source);
      }
    } catch (error) {
      if (!mounted || generation != _loadGeneration) return;
      if (autoFallback && _maybeFallbackToLocalBuiltin(source)) return;
      setState(() {
        _loading = false;
        _error = liveCleanError(error);
      });
    }
  }

  Future<void> _loadPlatforms({int? generation, String keepGroup = ''}) async {
    final source = _source;
    // 错误卡重试直达这里（不经 _loadSource）：同样重新
    // 武装记着的频道恢复，口径与 _loadSource 一致。
    if (_restoreTarget == null &&
        _lastSelection?.sourceId == source.id &&
        (_lastSelection?.hasChannel ?? false)) {
      _restoreTarget = _lastSelection;
    }
    final gen = generation ?? ++_loadGeneration;
    setState(() {
      _loading = true;
      _error = null;
      _platforms = const [];
      _channels = const [];
      _allChannels = const [];
      _group = '';
      _lastGood = null;
      _page = 1;
      _hasMore = false;
      _whosLibHasMore = false;
      _whosLibAppending = false;
      _apiHasMore = false;
      _apiAppending = false;
      _apiNextPage = 2;
    });
    try {
      // 内置片库走本地库出分类（首屏只有最新 / 排行榜，厂牌聚合
      // 异步补，见下方）；api 源（bilibili）走 B 站公开接口取分区，
      // pingtai 源走平台接口。每步过首屏看门狗（20 秒）。
      final testFetcher = livePlatformsFetcherForTest;
      final platforms = testFetcher != null
          ? await _guardedStep('拉分类', testFetcher(source))
          : source.endpoint.startsWith(whosLibScheme)
          ? await _guardedStep('拉分类', fetchWhosLibPlatforms())
          : source.protocol == LiveProtocol.api
          ? await _guardedStep('拉分类', fetchApiPlatforms(source))
          : await _guardedStep('拉分类', fetchPingtaiPlatforms(source));
      if (!mounted || gen != _loadGeneration) return;
      if (platforms.isEmpty) throw StateError('该直播源没有可用分类');
      setState(() {
        _platforms = platforms;
        _loading = false;
      });
      // 分组选取：重试保留的分组优先；其次记着的分组（按
      // 分类 id 对，收藏起播记的是分组名、按名也对）；都
      // 没有才落第一分组。记着的分组已不在表里时落第一
      // 分组出画，频道记忆不被顶掉（_consumeRestoreIndex
      // 对不上压住补写）。
      final restoreGroup = _restoreTarget?.sourceId == source.id
          ? _restoreTarget!.groupId
          : '';
      final target =
          keepGroup.isNotEmpty &&
              platforms.any((platform) => platform.id == keepGroup)
          ? keepGroup
          : restoreGroup.isNotEmpty &&
                platforms.any(
                  (platform) =>
                      platform.id == restoreGroup ||
                      platform.name == restoreGroup,
                )
          ? platforms
                .firstWhere(
                  (platform) =>
                      platform.id == restoreGroup ||
                      platform.name == restoreGroup,
                )
                .id
          : platforms.first.id;
      await _loadChannels(target);
      // 首屏（第一页频道）已经出来，厂牌聚合这时才异步补进分组栏：
      // 它是对 44.9 万行做 GROUP BY 的重活，绝不再挡首屏。
      if (source.endpoint.startsWith(whosLibScheme)) {
        unawaited(_appendWhosBrandPlatforms(gen));
      }
    } catch (error) {
      if (!mounted || gen != _loadGeneration) return;
      setState(() {
        _loading = false;
        _error = liveCleanError(error);
      });
    }
  }

  /// 内置片库厂牌分类异步补：首屏出来之后才算聚合，算完合并进
  /// 分组栏（已有的不重复加）；失败静默（只有最新 / 排行榜也够用，
  /// 用户点品牌筛选走的也是同一条聚合，见 bridge）。
  Future<void> _appendWhosBrandPlatforms(int gen) async {
    final brands = await fetchWhosLibBrandPlatforms();
    if (!mounted || gen != _loadGeneration || brands.isEmpty) return;
    setState(() {
      final existing = _platforms.map((platform) => platform.id).toSet();
      _platforms = [
        ..._platforms,
        for (final brand in brands)
          if (!existing.contains(brand.id)) brand,
      ];
    });
  }

  /// 列表型源（m3u）取数接口没有分页参数：整表一次拉回，
  /// 按 60 条一页展示追加，与火蚁TV 的滚动续载行为一致。
  /// 内置片库是远端分页：本地表滑到底且远端还有页时也要续载。
  void _applyPage() {
    setState(() {
      _channels = _allChannels.take(_page * _pageSize).toList();
      _hasMore =
          _source.paginated &&
          (_allChannels.length > _page * _pageSize ||
              _whosLibHasMore ||
              _apiHasMore);
    });
  }

  /// 滑到底续载：本地表还有未显示的只翻本地页；内置片库本地表滑到底
  /// 且远端还有页时调 _loadChannels append 续一页。
  void _loadMore() {
    if (_page * _pageSize < _allChannels.length) {
      _page++;
      _applyPage();
      return;
    }
    if (_source.endpoint.startsWith(whosLibScheme) &&
        _whosLibHasMore &&
        !_loading &&
        !_whosLibAppending) {
      unawaited(_loadChannels(_group, append: true));
    }
    if (_source.protocol == LiveProtocol.api &&
        _apiHasMore &&
        !_loading &&
        !_apiAppending) {
      unawaited(_loadChannels(_group, append: true));
    }
  }

  /// 当前分类没频道/拉取失败且无可保留的原分类时，逐个试其他
  /// 分类，自动切到第一个有频道的；全空/全失败返回 false 落原报错。
  Future<bool> _switchToNonEmptyPlatform(String failedId) async {
    for (final other in _platforms) {
      if (other.id == failedId) continue;
      _lastGood = null;
      _group = '';
      await _loadChannels(other.id, autoSwitch: false);
      if (!mounted) return true;
      if (_channels.isNotEmpty && _error == null) return true;
    }
    _group = failedId;
    return false;
  }

  Future<void> _loadChannels(
    String id, {
    bool append = false,
    bool autoSwitch = true,
    bool userPicked = false,
  }) async {
    final source = _source;
    if (id == _favouritesId) {
      _loadGeneration++;
      final channels = _visibleFavourites;
      _lastGood = (group: id, channels: channels);
      // 切到收藏只换列表，不打断正在播放的频道。
      setState(() {
        _group = id;
        _allChannels = channels;
        _channels = channels;
        _error = null;
        _loading = false;
        _page = 1;
        _hasMore = false;
        _whosLibHasMore = false;
        _whosLibAppending = false;
        _apiHasMore = false;
        _apiAppending = false;
      });
      return;
    }
    final platform = _platforms.where((entry) => entry.id == id).firstOrNull;
    if (platform == null) return;
    if (append && !_hasMore) return;
    if (!append && id == _group) {
      // 点的正是当前分组、但记忆不在这个源/分组（自动切
      // 过来的）：用户明确选了它，记当前分组+正在播频道。
      if (userPicked &&
          (_lastSelection?.sourceId != source.id ||
              _lastSelection?.groupId != id)) {
        final channel = _channel;
        if (channel != null) {
          _rememberChannel(channel, _route);
        } else {
          _remember(LiveLastSelection(sourceId: source.id, groupId: id));
        }
      }
      return;
    }
    if (userPicked && !append) {
      // 用户真点了分组：先记源+分组（频道到手自动起播再
      // 补），待恢复的旧频道作废——他已经离开那个频道了。
      _restoreTarget = null;
      _remember(LiveLastSelection(sourceId: source.id, groupId: id));
      _scrollGridToRow(0);
    }
    if (!append) _lastGood = (group: _group, channels: _channels);
    final gen = _loadGeneration;
    setState(() {
      _group = id;
      _error = null;
      if (!append) {
        _loading = true;
        _hasMore = false;
        _page = 1;
        _route = 0;
        _channels = const [];
        _allChannels = const [];
        _apiHasMore = false;
        _apiNextPage = 2;
      } else if (source.endpoint.startsWith(whosLibScheme)) {
        _whosLibAppending = true;
      } else if (source.protocol == LiveProtocol.api) {
        _apiAppending = true;
      }
    });
    try {
      // api 源（bilibili）按分区调房间列表接口，只拉第 1 页（每页 30 条）；
      // pingtai 源走平台接口；内置片库按页读库（120 条/页，append 续载）。
      final isWhosLib = source.endpoint.startsWith(whosLibScheme);
      final channelsFetcher = liveChannelsFetcherForTest;
      final channels = channelsFetcher != null
          ? await _guardedStep('拉频道', channelsFetcher(source, platform))
          : isWhosLib
          ? await _guardedStep(
              '拉频道',
              fetchWhosLibChannels(
                platform,
                page: append ? _whosLibNextPage : 1,
              ),
            )
          : source.protocol == LiveProtocol.api
          ? await _guardedStep(
              '拉频道',
              fetchApiChannels(
                source,
                platform,
                page: append ? _apiNextPage : 1,
              ),
            )
          : await _guardedStep('拉频道', fetchPingtaiChannels(source, platform));
      if (!mounted || gen != _loadGeneration) return;
      if (!append && channels.isEmpty && autoSwitch) {
        // 记着的分组这次没频道被自动切走：记忆保留原分组/
        // 频道，不被自动切到的分组顶掉（下次它有频道了
        // 还能恢复；用户自己选才覆盖）。
        if (_restoreTarget?.sourceId == source.id) {
          if (_restoreTarget!.hasChannel) {
            _suppressAutoplayRemember = true;
          }
          _restoreTarget = null;
        }
        if (await _switchToNonEmptyPlatform(id)) return;
      }
      if (!append) _lastGood = (group: id, channels: channels);
      // 记忆恢复（非续载）：记着的频道在表里起播它+记着
      // 的线路，靠后先展开分页；对不上起播第一条、记忆
      // 保留（见 _consumeRestoreIndex）。
      final restore = append ? null : _consumeRestoreIndex(channels);
      final startIndex = restore?.index ?? 0;
      setState(() {
        if (append && (isWhosLib || source.protocol == LiveProtocol.api)) {
          // 续载：新一页追加到已加载表尾，不重置 _page（滚动位置不变）；
          // api 源按房间号去重（直播列表滚动期间房间进出会重叠）。
          final seen = _allChannels.map((c) => '${c.token}|${c.title}').toSet();
          _allChannels = [
            ..._allChannels,
            for (final channel in channels)
              if (seen.add('${channel.token}|${channel.title}')) channel,
          ];
        } else {
          _allChannels = channels;
          _page = startIndex ~/ _pageSize + 1;
        }
        if (isWhosLib) _whosLibHasMore = channels.length >= whosLibPageSize;
        if (source.protocol == LiveProtocol.api) {
          _apiHasMore = channels.length >= 30;
          if (append) {
            _apiNextPage++;
          } else {
            _apiNextPage = 2;
          }
        }
        _whosLibAppending = false;
        _apiAppending = false;
        _loading = false;
      });
      _applyPage();
      if (!append && channels.isNotEmpty) {
        final route = (restore?.route ?? 0).clamp(
          0,
          channels[startIndex].urls.length - 1,
        );
        unawaited(_loadInline(startIndex, route: route));
        _rememberAutoplay(channels[startIndex], route);
        _scrollGridToRow(startIndex);
      }
    } catch (error) {
      if (!mounted || gen != _loadGeneration) return;
      if (!append && autoSwitch && (_lastGood?.channels.isEmpty ?? true)) {
        // 同空分组自动切：记着的分组拉取失败被切走，记忆
        // 保留不被自动切到的分组顶掉。
        if (_restoreTarget?.sourceId == source.id) {
          if (_restoreTarget!.hasChannel) {
            _suppressAutoplayRemember = true;
          }
          _restoreTarget = null;
        }
        if (await _switchToNonEmptyPlatform(id)) return;
      }
      final restore = _lastGood;
      final fallback =
          !append && restore != null && restore.channels.isNotEmpty;
      setState(() {
        _loading = false;
        _whosLibAppending = false;
        _apiAppending = false;
        if (fallback) {
          _group = restore.group;
          _allChannels = restore.channels;
          _channels = restore.channels;
          _error = null;
        } else {
          _error = liveCleanError(error);
        }
      });
      if (fallback && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${platform.name} 暂时不可用，已保留原分类')),
        );
      }
    }
  }

  /// 切换直播源：调公共站点切换弹窗（与魔蚁 live_screen._pickSource
  /// 同款：sectionName 传“直播”，不传 enableZoneFlip、不分区翻页）。
  /// 没开 18 成人直播源不显示（B7，2026-12-16 定版「没开
  /// 18 只不显示成人站点」）：内置只剩非成人源、成人订阅
  /// 同样藏。注：与 12.85「门禁已删、整页直接显示」旧口径
  /// 冲突，按最新定版执行，交卷已明示。
  /// 注意：旧弹窗里「导入的频道」那行的副标题（已存频道数 / m3u 地址）
  /// 在公共弹窗里没有位置，随这次对齐去掉，与魔蚁版一致。
  Future<void> _pickSource() async {
    // 列源前先走装载就绪口（2026-11-29 复盘）：站点库的 27 个
    // 直播源靠 SiteLibraryService.load() 组装进 sqlSources，
    // 冷启那程没装上时这里补装，不再只剩内置片库＋哔哩哔哩。
    // 装载无界等待会让弹窗永远打不开（装载卡住时用户点切源没反应）：
    // 最多等 3 秒，超时先按现有源表开弹窗，装载在后台继续、下次
    // 打开即齐。
    // 直播源还没组出来（只剩原生两源）时多等：慢机装载/自愈
    // 超过 3 秒就开弹窗，用户看到的正是「直播源没了」，
    // 有人快有人慢（2026-12-13 定根）。已齐时 3 秒足够。
    // 内置 27 源直读随包资产，不再等站点库装载；站点库只补
    // 额外行，最多等 3 秒。
    // 直播与影视分开（2026-12-17 用户令）：弹窗只等直播
    // 内置抽取，不等影视站点库装载——市场装完影视站表
    // 重装/覆盖不许拖住或清掉直播表。
    // 目录兜底保证表恒 29 源，抽取只为把占位端点换成落盘
    // 文件：最多等 3 秒就开弹窗，抽取转后台继续，不再让
    // 用户等满 30 秒还只看到原生两源（2026-12-17 147 定根）。
    await LiveSources.ensureBuiltinLoaded(
      force: true,
    ).timeout(const Duration(seconds: 3), onTimeout: () {});
    await MidnightGate.ensureLoaded();
    if (!mounted) return;
    final adultOn = MidnightGate.activated.value;
    final visibleSubs = [
      for (final sub in _subscriptions)
        if (adultOn || !sub.adult) sub,
    ];
    final sources = [
      ...LiveSources.visibleBuiltin(),
      for (final sub in visibleSubs) liveSourceForSubscription(sub),
    ];
    final grouped = visibleSubs.isNotEmpty;
    final picked = await showSitePickerDialog(
      context,
      sectionName: '直播',
      currentId: _source.id,
      onDeleteSite: _deleteImportedSource,
      groups: [
        SourcePickerGroup(
          title: '直播内置',
          entries: [
            for (final source in LiveSources.visibleBuiltin())
              SourcePickerEntry(
                id: source.id,
                name: source.name,
                // 内置 29 源不可删：只有订阅源给删除能力。
                deletable: false,
              ),
          ],
        ),
        if (grouped)
          SourcePickerGroup(
            title: '导入源',
            entries: [
              for (final sub in visibleSubs)
                SourcePickerEntry(
                  id: sub.sourceId,
                  name: sub.name,
                  deletable: true,
                ),
            ],
          ),
      ],
    );
    if (picked == null || !mounted) return;
    final source = sources.where((item) => item.id == picked).firstOrNull;
    if (source != null && source.id != _source.id) {
      // 用户真选了源：立即记为上次源（频道到手自动起播
      // 再补频道），选完马上退出下次也恢复这个源。
      _restoreTarget = null;
      _remember(LiveLastSelection(sourceId: source.id));
      unawaited(_loadSource(source));
    } else if (source != null && _lastSelection?.sourceId != source.id) {
      // 点的正是当前源、但它不是记着的源（自动回落落到
      // 这里）：用户明确选了它，记当前源+正在播的频道。
      final channel = _channel;
      if (channel != null) {
        _rememberChannel(channel, _route);
      } else {
        _remember(LiveLastSelection(sourceId: source.id));
      }
    }
  }

  /// 选源弹窗长按删除（走弹窗自带的 onDeleteSite）：只有订阅源
  /// 会走到这里（内置条目 deletable=false，弹窗不给删除入口）。
  /// 删的是当前正在看的源时，先回落到默认源再删记录。
  Future<bool> _deleteImportedSource(SourcePickerEntry entry) async {
    final sub = _subscriptionFor(entry.id);
    if (sub == null) return false;
    // 记着的正是被删的源：清记忆，下次进页走默认源，
    // 不恢复一个已不存在的源。回落默认源起播不写记忆。
    if (_lastSelection?.sourceId == entry.id) _lastSelection = null;
    if (_restoreTarget?.sourceId == entry.id) _restoreTarget = null;
    unawaited(_store.clearLastSelectionIfSource(entry.id));
    if (_source.id == entry.id) {
      unawaited(_loadSource(LiveSources.defaultSource, autoFallback: true));
    }
    await LiveSubscriptionStore.instance.remove(sub.id);
    return true;
  }

  void _selectChannel(int index) {
    if (index < 0 || index >= _channels.length) return;
    // 用户真选了频道（点格/上下滑/触控上下频道都走这里）：
    // 记源+分组+频道+线路，下次进直播区恢复这个频道起播。
    // 换频道线路回 0、同频道重选沿用当前线路，与 _loadInline
    // 的取线口径一致。
    _rememberChannel(_channels[index], index == _index ? _route : 0);
    unawaited(_loadInline(index));
  }

  /// 三列网格线路列点按：当前频道切到该线路重播（与全屏页
  /// _loadChannel(keepRoute) 同一条取址逻辑：urls[route] 起播）。
  void _selectRoute(int route) {
    if (route == _route) return;
    final channel = _channel;
    if (channel != null) _rememberChannel(channel, route);
    unawaited(_loadInline(_index, route: route));
  }

  static String _epgClock(DateTime time) =>
      '${time.hour.toString().padLeft(2, '0')}:'
      '${time.minute.toString().padLeft(2, '0')}';

  /// 节目单弹层：当前频道今天的节目（按时间正序，打开时滚到
  /// 正在播的那条）。正在播的标「正在播」；已播完的在频道带
  /// 回看模板、且模板真能生成地址时可点回看，生成不出地址的
  /// 置灰不可点；没回看模板时只看单子，不给假入口。
  Future<void> _showProgrammeSheet(LiveChannel channel) async {
    final guide = _epgGuide;
    if (guide == null) return;
    final all = guide.programmesFor(channel);
    if (all.isEmpty) return;
    final now = DateTime.now();
    // 只列今天这一天的节目：结束晚于今天零点、开始早于明天
    // 零点（跨零点的节目按这个口径不会被漏掉）；节目单文件
    // 常含多天，全列出来太长。一条都不剩时回落全表。
    final dayStart = DateTime(now.year, now.month, now.day);
    final dayEnd = dayStart.add(const Duration(days: 1));
    final todays = [
      for (final item in all)
        if (item.end.isAfter(dayStart) && item.start.isBefore(dayEnd)) item,
    ];
    final list = todays.isEmpty ? all : todays;
    final currentIndex = list.indexWhere((item) => item.contains(now));
    final scroll = ScrollController(
      initialScrollOffset: currentIndex > 0 ? currentIndex * 56.0 : 0,
    );
    final picked = await showModalBottomSheet<LiveEpgProgramme>(
      context: context,
      showDragHandle: true,
      backgroundColor: moyiSheetFillNow,
      builder: (sheetContext) => SafeArea(
        child: SizedBox(
          height: 420,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
                child: Text(
                  '${channel.title} · 节目单',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Expanded(
                child: ListView.builder(
                  key: const ValueKey('live-epg-list'),
                  controller: scroll,
                  itemCount: list.length,
                  itemBuilder: (itemContext, index) {
                    final item = list[index];
                    final playing = item.contains(now);
                    final past = item.end.isBefore(now) || item.end == now;
                    // 能不能点回看当场按模板验：生成不出地址的
                    // 节目置灰不可点，不给假入口。
                    final catchupUrl = past && channel.catchup != null
                        ? formatLiveCatchupUrl(
                            catchup: channel.catchup!,
                            liveUrl: channel.url,
                            start: item.start,
                            end: item.end,
                          )
                        : null;
                    return ListTile(
                      key: ValueKey('live-epg-item-$index'),
                      enabled: catchupUrl != null,
                      leading: Text(
                        _epgClock(item.start),
                        style: TextStyle(color: moyiBodyOnDark),
                      ),
                      title: Text(
                        item.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: catchupUrl != null || playing
                              ? Colors.white
                              : moyiMutedOnDark,
                        ),
                      ),
                      subtitle: Text(
                        '${_epgClock(item.start)}–${_epgClock(item.end)}',
                        style: TextStyle(color: moyiMutedOnDark),
                      ),
                      trailing: playing
                          ? const Chip(label: Text('正在播'))
                          : catchupUrl != null
                          ? Icon(Icons.replay_rounded, color: moyiCyan)
                          : null,
                      onTap: catchupUrl != null
                          ? () => Navigator.of(sheetContext).pop(item)
                          : null,
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
    scroll.dispose();
    if (picked == null || !mounted) return;
    _playCatchup(channel, picked);
  }

  /// 回看起播：按频道回看模板生成该节目的回看地址，直接以该
  /// 地址起播当前频道（列表不动，用户再切分组/切源重拉列表后
  /// 该频道自然恢复直播地址）。生成不出地址时如实提示。
  void _playCatchup(LiveChannel channel, LiveEpgProgramme programme) {
    final catchup = channel.catchup;
    if (catchup == null) return;
    final url = formatLiveCatchupUrl(
      catchup: catchup,
      liveUrl: channel.url,
      start: programme.start,
      end: programme.end,
    );
    if (url == null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('这个节目生成不了回看地址')));
      return;
    }
    final index = _channels.indexWhere((entry) => entry.key == channel.key);
    if (index < 0) return;
    // 回看也是用户选了这个频道：记频道本身（不记回看
    // 地址，下次恢复播直播点）。
    _rememberChannel(channel, index == _index ? _route : 0);
    unawaited(_loadInline(index, overrideUrl: url));
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('回看：${programme.title}')));
  }

  Future<void> _openFullscreen({bool shuajuLive = false}) async {
    if (_channels.isEmpty || !mounted) return;
    await _player?.pause();
    if (!mounted) return;
    _fullscreenOpened = true;
    await Navigator.push<void>(
      context,
      MaterialPageRoute<void>(
        builder: (_) => LivePlayerPage(
          channels: _channels,
          startIndex: _index,
          source: _source,
          startRoute: _route,
          shuajuLive: shuajuLive,
          // 全屏里换频道/线路同样写记忆，分组 id 带过去
          // 才能恢复到同一分组（收藏视图传空、按频道自
          // 己的源与分组记）。
          groupId: _group == _favouritesId ? '' : _group,
          fromFavourites: _group == _favouritesId,
        ),
      ),
    );
    _fullscreenOpened = false;
    if (!mounted) return;
    _sleepTimer.pausePlayback = _pauseInlineHandler;
    // 全屏页内可能换了频道，内嵌播回自己当前频道。
    if (_tabVisible) _resumeInline();
  }

  /// 起播停滞看门狗：从起播/进入 buffering 开始计时，15 秒内没
  /// 等到首帧或缓冲结束就落报错卡（带「重新连接」重试）。上游流
  /// 假死（不断开、不报错、不出首帧）时播放区以前会无限转圈。
  void _armBufferWatchdog(int generation, NativePlayer player) {
    _bufferWatchdog?.cancel();
    _bufferWatchdog = Timer(_bufferStallLimit, () {
      if (!_isCurrentPlayer(generation, player)) return;
      if ((_channel == null || liveDrmForChannel(_channel!) == null) &&
          _tryNextRoute()) {
        return;
      }
      if (mounted) {
        setState(() {
          // DRM 频道本就不起播、不会走到这里；万一判定口径变化
          // 走到了，报错卡同样不给「重新连接」这类无效入口。
          if (_channel != null && liveDrmForChannel(_channel!) != null) {
            _playerError = _drmBlockedMessage;
            _playerErrorDrm = true;
          } else {
            _playerError = '直播信号停滞：超过 15 秒没有新画面，请重新连接或换一个频道';
            _playerErrorDrm = false;
          }
          _initVideo = false;
        });
      }
    });
  }

  /// DRM 明示文案：带加密的频道当前播放器解不了密，如实说明，
  /// 不装作信号问题、不给无效的重试入口。
  static const _drmBlockedMessage = '该频道带 DRM 加密，当前播放器无法解密，暂时播不了';

  void _disarmBufferWatchdog() {
    _bufferWatchdog?.cancel();
    _bufferWatchdog = null;
  }

  /// 内嵌起播：[route] 指定线路（缺省时同频道沿用当前线路、
  /// 换频道回线路 0）；[overrideUrl] 是回看起播用的现成地址，
  /// 给了就直接播它、不再按线路取址。
  /// 线路失效自动切换（2026-12-20 用户令全部区域）：当前线
  /// 判死切下一条没试过的线路，全试完回 false 交报错卡。
  /// 回看 overrideUrl 起播不走线路表，不自动切。
  bool _tryNextRoute() {
    final channel = _channel;
    if (!mounted || channel == null) return false;
    _triedRoutes.add(_route);
    final next = nextUntriedRoute(_route, channel.urls.length, _triedRoutes);
    if (next == null) return false;
    // 自动切到的活线路顺带更新记忆线路（仅当前源正是
    // 记着的源时，口径同 _rememberAutoplay）：下次恢复
    // 直接走活线，不再先撞死线。回落源的自动切线不写。
    if (_lastSelection?.sourceId == _source.id) {
      _rememberChannel(channel, next);
    }
    unawaited(_loadInline(_index, route: next, autoRouteSwitch: true));
    return true;
  }

  Future<void> _loadInline(
    int index, {
    int? route,
    String? overrideUrl,
    bool autoRouteSwitch = false,
  }) async {
    if (!autoRouteSwitch) {
      _triedRoutes.clear();
      _audioReloaded = false;
    }
    if (_channels.isEmpty) return;
    _sleepTimer.clearSleepPaused();
    final generation = ++_playerGeneration;
    final target = index.clamp(0, _channels.length - 1);
    final channel = _channels[target];
    final effectiveRoute = overrideUrl != null
        ? _route
        : (route ?? (target == _index ? _route : 0));
    await _teardownPlayer();
    if (!mounted || generation != _playerGeneration) return;
    setState(() {
      _index = target;
      _route = effectiveRoute.clamp(0, channel.urls.length - 1);
      _initVideo = true;
      _playing = false;
      _playerError = null;
      _playerErrorDrm = false;
    });
    // DRM 明示：判定带 DRM 的频道不起播、不重连，直接落明示
    // 报错卡（报错卡按 _playerErrorDrm 不给「重新连接」入口）。
    // 魔蚁主树此处分流 EXO pane（5203915，TvboxPlayerPlugin 的
    // drm 参数 + dash 模块），本应用无对应通路（NativePlayer 插件
    // 无 MediaDrm、gradle 无 dash 模块），能归一化也统一出明示卡。
    if (liveDrmForChannel(channel) != null) {
      setState(() {
        _playerError = _drmBlockedMessage;
        _playerErrorDrm = true;
        _initVideo = false;
      });
      return;
    }
    final player = NativePlayer();
    _player = player;
    _subscribe(player, generation);
    _armBufferWatchdog(generation, player);
    try {
      // api 源（bilibili）列表里只有房间号没有直链，播之前按 token
      // 现取播放地址；解析出的直链写回列表，收藏时才能存下可播地址。
      // 平台房间地址是明文 http FLV：直接给 ExoPlayer 会被 App 的明文
      // 策略拦掉（列表能拉、一点播就失败），先走本地中继转成 127.0.0.1。
      // 多线路频道按当前线路取址（与全屏页 _loadChannel 同口径）。
      var playUrl =
          overrideUrl ?? channel.urls[_route.clamp(0, channel.urls.length - 1)];
      if (overrideUrl == null &&
          _source.protocol == LiveProtocol.api &&
          playUrl.isEmpty) {
        final resolved = await resolveLiveApiPlayUrl(_source, channel);
        if (resolved.isEmpty) throw StateError('该频道暂时无法播放');
        playUrl = resolved;
        final fixed = channel.copyWith(url: playUrl, urls: [playUrl]);
        // 收藏视图的列表是 LiveStore.favourites 的不可改包装，写回会抛
        // UnsupportedError：只在能写的列表上换，写不进也不影响本次播放。
        for (final list in [_channels, _allChannels]) {
          try {
            final at = list.indexWhere((entry) => entry.key == channel.key);
            if (at >= 0) list[at] = fixed;
          } catch (_) {}
        }
      }
      playUrl = await playableLiveUrl(playUrl);
      await player.create(playUrl, '');
      if (!_isCurrentPlayer(generation, player)) {
        await player.dispose();
        return;
      }
      if (player.lastError case final Object error) throw error;
      await player.play();
      // 切频道/切线路新建的播放器带上当前倍速与静音。
      if (_rate != 1) await player.setRate(_rate);
      await player.setVolume(_muted ? 0 : 1);
      if (!_isCurrentPlayer(generation, player)) return;
      _armAudioAssurance(generation, player);
      if (mounted) {
        setState(() => _playing = true);
        _scheduleControlsHide();
      }
    } catch (error) {
      if (!_isCurrentPlayer(generation, player)) return;
      _disarmBufferWatchdog();
      if (overrideUrl == null && _tryNextRoute()) return;
      if (mounted) {
        setState(() {
          _playerError = error.toString();
          _initVideo = false;
        });
      }
    }
  }

  bool _isCurrentPlayer(int generation, NativePlayer player) =>
      mounted && generation == _playerGeneration && identical(_player, player);

  void _subscribe(NativePlayer player, int generation) {
    _subs = [
      player.textureIdStream.listen((_) {
        if (_isCurrentPlayer(generation, player) && mounted) setState(() {});
      }),
      player.firstFrameStream.listen((_) {
        if (_isCurrentPlayer(generation, player) && mounted) {
          _disarmBufferWatchdog();
          setState(() => _initVideo = false);
        }
      }),
      // 用播放意图（playWhenReady）不用实际出画状态：缓冲中
      // 意图仍是播放，暂停钮/触控层常显口径都按意图走。
      player.playWhenReadyStream.listen((playing) {
        if (_isCurrentPlayer(generation, player) && mounted) {
          setState(() => _playing = playing);
          unawaited(ScreenAwake.set(_screenAwakeOwner, playing));
          // 暂停时触控层常显，恢复播放后重新计隐藏时。
          if (playing) {
            _scheduleControlsHide();
          } else {
            _controlsHideTimer?.cancel();
            if (!_controlsVisible) {
              setState(() => _controlsVisible = true);
            }
          }
        }
      }),
      player.bufferingStream.listen((_) {
        if (_isCurrentPlayer(generation, player) && mounted) {
          // 缓冲开始重新计时，缓冲结束撤掉看门狗。
          if (player.buffering) {
            _armBufferWatchdog(generation, player);
          } else {
            _disarmBufferWatchdog();
          }
          setState(() {});
        }
      }),
      player.videoSizeStream.listen((_) {
        if (_isCurrentPlayer(generation, player) && mounted) setState(() {});
      }),
      player.errorStream.listen((error) {
        if (_isCurrentPlayer(generation, player) && mounted) {
          _disarmBufferWatchdog();
          if (_tryNextRoute()) return;
          setState(() {
            _playerError = error.toString();
            _initVideo = false;
          });
        }
      }),
    ];
  }

  /// 无声自检：起播后 1.2 秒先选轨/恢复音量，4 秒复检仍枚举
  /// 不到音轨（流本身无音轨或编码不被识别）就换下一条线路，
  /// 单线路则整流重拉一次（api 源现取新地址），不无限重试。
  void _armAudioAssurance(int generation, NativePlayer player) {
    _audioAssuranceTimer?.cancel();
    var checks = 0;
    void schedule(Duration delay) {
      _audioAssuranceTimer = Timer(delay, () async {
        if (!_isCurrentPlayer(generation, player)) return;
        checks++;
        final hasAudio = await player.ensureAudioTrackSelected(
          muted: _muted,
        );
        if (!_isCurrentPlayer(generation, player) || hasAudio) return;
        // 还没出首帧/仍在缓冲时音轨没枚举到不算无声，
        // 延后复检（最多三轮），不误换线。
        if (checks < 2 || (!player.firstFrameRendered && checks < 4)) {
          schedule(const Duration(milliseconds: 2800));
          return;
        }
        if (_tryNextRoute()) return;
        if (!_audioReloaded) {
          _audioReloaded = true;
          unawaited(
            _loadInline(_index, route: _route, autoRouteSwitch: true),
          );
        }
      });
    }

    schedule(const Duration(milliseconds: 1200));
  }

  /// 拆旧播放器并等它彻底释放：首次进直播时多路自愈重载
  /// 并发建播，旧播放器 dispose 未完新播放器就 play，两边
  /// 抢音频焦点，旧的释放时放弃焦点把新的压成无声（画面
  /// 在播）——切一次站点重建播放器就恢复，正是这个竞态。
  /// 起播路径必须 await 本方法再建新播放器，与切源后一致。
  Future<void> _teardownPlayer() async {
    _disarmBufferWatchdog();
    _audioAssuranceTimer?.cancel();
    _audioAssuranceTimer = null;
    for (final sub in _subs) {
      unawaited(sub.cancel());
    }
    _subs = [];
    final player = _player;
    _player = null;
    if (player != null) await player.dispose();
  }

  Future<void> _showSleepTimer() async {
    _controlsHideTimer?.cancel();
    await showLiveSleepTimerDialog(context);
    if (mounted) {
      setState(() {});
      _scheduleControlsHide();
    }
  }

  /// 触控层显隐与自动隐藏（与点播铬层同口径 3 秒）：
  /// 暂停/报错时不隐藏，中央播放钮与重试入口常显。
  void _scheduleControlsHide() {
    _controlsHideTimer?.cancel();
    if (!_playing || _playerError != null) return;
    _controlsHideTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && _playing) {
        setState(() => _controlsVisible = false);
      }
    });
  }

  void _toggleControls() {
    setState(() => _controlsVisible = !_controlsVisible);
    if (_controlsVisible) _scheduleControlsHide();
  }

  void _showControls() {
    if (!_controlsVisible) setState(() => _controlsVisible = true);
    _scheduleControlsHide();
  }

  Future<void> _togglePlay() async {
    final player = _player;
    if (player == null || _channels.isEmpty) return;
    _sleepTimer.clearSleepPaused();
    // 先翻意图态再下发：原生状态事件回来前按钮图标与
    // 触控层常显口径就已对齐，不等事件。
    setState(() => _playing = !_playing);
    if (!_playing) {
      await player.pause();
    } else {
      await player.play();
    }
    _showControls();
  }

  void _stepChannel(int delta) {
    if (_channels.length < 2) return;
    final next = (_index + delta) % _channels.length;
    _selectChannel(next < 0 ? next + _channels.length : next);
    _showControls();
  }

  void _toggleMuted() {
    setState(() => _muted = !_muted);
    unawaited(_player?.setVolume(_muted ? 0 : 1));
    _showControls();
  }

  void _toggleFill() {
    // 触控循环三档：完整 → 等比铺满 → 拉伸铺满（全局档）。
    final mode = PlayerDisplayPreferences.cycleMode();
    setState(() => _fillScreen = mode != PlayerDisplayMode.fit);
    _showControls();
  }

  /// 倍速选择：档位与点播/全屏页同一份倍率表，选中即调宿主
  /// setRate（直播变速会漂移回直播点，是直播固有边界）。
  Future<void> _showSpeedPicker() async {
    _controlsHideTimer?.cancel();
    final picked = await showModalBottomSheet<double>(
      context: context,
      backgroundColor: const Color(0xFF1B1B1F),
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  '倍速',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
            for (final rate in PlayerPreferences.playbackRates)
              ListTile(
                key: ValueKey('live-inline-rate-$rate'),
                title: Text(
                  '${rate == rate.roundToDouble() ? rate.toInt() : rate}x',
                  style: const TextStyle(color: Colors.white),
                ),
                trailing: rate == _rate
                    ? const Icon(Icons.check, color: Colors.white)
                    : null,
                onTap: () => Navigator.of(sheetContext).pop(rate),
              ),
          ],
        ),
      ),
    );
    if (!mounted) return;
    if (picked != null) {
      setState(() => _rate = picked);
      await _player?.setRate(picked);
    }
    _showControls();
  }

  /// 线路选择：多线路弹线路表，单线路如实提示（与全屏页同口径）。
  Future<void> _selectRouteFromControls() async {
    final channel = _channel;
    if (channel == null) return;
    if (channel.urls.length < 2) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('当前频道只有一条线路'),
          duration: Duration(seconds: 2),
        ),
      );
      _showControls();
      return;
    }
    _controlsHideTimer?.cancel();
    final picked = await showModalBottomSheet<int>(
      context: context,
      showDragHandle: true,
      backgroundColor: moyiSheetFillNow,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var index = 0; index < channel.urls.length; index++)
              ListTile(
                dense: true,
                leading: Icon(Icons.route_rounded, color: moyiMutedOnDark),
                title: Text(
                  '线路 ${index + 1}',
                  style: const TextStyle(color: Colors.white),
                ),
                trailing: index == _route
                    ? const Icon(Icons.check, color: Colors.white)
                    : null,
                onTap: () => Navigator.pop(sheetContext, index),
              ),
          ],
        ),
      ),
    );
    if (!mounted) return;
    if (picked != null) _selectRoute(picked);
    _showControls();
  }

  @override
  Widget build(BuildContext context) {
    // 直播页整页直接显示（门禁已删，空壳版去游戏，2026-12-10）。
    return Scaffold(
      backgroundColor: Colors.transparent,
      // 目标版式没有顶栏：播放器直接贴顶（16:9），切换源在信息行
      // 右端的 56 钮；导入走悬浮「+」，钉在线路列最后一条线路下方右侧
      // （见 _lists）。此前右边居中的落法压在投屏卡下半截上，
      // 用户 2026-11-27 09:06 实拍指出位置不对、令移到线路下面。
      body: MoyiPageBackground(
        child: SafeArea(
          top: true,
          bottom: false,
          child: LayoutBuilder(
            builder: (context, constraints) {
              // 舞台比例跟画面走：竖屏流加高舞台放大画面
              //（旧口径恒 16:9，竖屏流只占中间一小条，
              // 用户 2026-12-15 截图「直播是这么点大」）。
              // 但舞台封顶保底下方面板（2026-12-27 用户追加：
              // 站点/刷剧/正在播放/预览那一行框框往上缩一点、
              // 下面频道也缩小一点，现在看不见频道列表）：
              // 竖屏流 0.85 比例在矮视口（壳内顶栏+底栏夹着）
              // 把信息行与频道列挤到只剩一两行。给面板留
              // 视口高 45%（240–330 夹住，含 60 信息行后
              // 频道列至少约四行可见可滚），舞台只吃剩下的，
              // 画面在舞台内完整显示留黑边不裁不压。
              final aspect = liveStageAspectRatio(
                (_player != null && _player!.videoWidth > 0)
                    ? _player!.displayAspectRatio
                    : 0,
              );
              final reserve = (constraints.maxHeight * 0.45).clamp(
                240.0,
                330.0,
              );
              final natural = constraints.maxWidth / aspect;
              final cap = constraints.maxHeight - reserve;
              final stageHeight = natural < cap
                  ? natural
                  : (cap < 140 ? 140.0 : cap);
              return Column(
                children: [
                  SizedBox(height: stageHeight, child: _videoArea()),
                  Expanded(child: _panel()),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _videoArea() {
    final channel = _channel;
    final player = _player;
    final texture = player?.textureId;
    final waiting =
        _initVideo ||
        texture == null ||
        player == null ||
        !player.firstFrameRendered ||
        player.videoWidth <= 0 ||
        player.videoHeight <= 0;
    return ColoredBox(
      key: const ValueKey('live-stage'),
      color: Colors.black,
      child: Stack(
        fit: StackFit.expand,
        children: [
          // 画面层：完整显示保比例留黑边，铺满档等比放大裁剪
          //（LiveVideoSurface 与全屏页共用，永不拉伸压扁）。
          if (texture != null)
            LiveVideoSurface(
              player: player!,
              textureKey: const ValueKey('live-inline-texture'),
              fill: _fillScreen,
            ),
          if (_playerError == null &&
              !_loading &&
              channel == null &&
              _channels.isEmpty)
            const Center(
              child: Text(
                '选择频道开始播放',
                style: TextStyle(color: Color(0xFF8B8F99), fontSize: 12),
              ),
            ),
          // 触控手势层盖在视频上、按钮之下：点画面显隐触控层
          //（点播同款，旧口径点画面直接进全屏、画面上一个按钮
          // 都没有，用户 2026-12-15 令加上触控按钮）、双击
          // 播放/暂停、上下滑切频道；报错时不盖，报错卡自己的
          // 重试按钮先响应。
          if (_playerError == null)
            Positioned.fill(
              child: GestureDetector(
                key: const ValueKey('live-stage-gesture'),
                behavior: HitTestBehavior.opaque,
                onTap: _toggleControls,
                onDoubleTap: () => unawaited(_togglePlay()),
                onVerticalDragEnd: (details) {
                  final velocity = details.primaryVelocity ?? 0;
                  if (velocity < -200) {
                    _stepChannel(1);
                  } else if (velocity > 200) {
                    _stepChannel(-1);
                  }
                },
                child: const SizedBox.expand(),
              ),
            ),
          if (_playerError != null)
            Positioned.fill(
              child: ColoredBox(
                color: Colors.black.withValues(alpha: .82),
                child: Theme(
                  data: ThemeData.dark(),
                  // DRM 明示卡不给「重新连接」：重连也解不了密，
                  // 给了只会让用户白点（标题与图标也换成加密口径）。
                  child: _playerErrorDrm
                      ? LiveStatusPanel(
                          title: '该频道带 DRM 加密',
                          message: _playerError!,
                          icon: Icons.lock_rounded,
                        )
                      : LiveStatusPanel(
                          title: '直播暂时中断',
                          message: _playerError!,
                          icon: Icons.wifi_off_rounded,
                          action: '重新连接',
                          onRetry: () {
                            if (_channels.isNotEmpty) {
                              unawaited(_loadInline(_index));
                            }
                          },
                        ),
                ),
              ),
            )
          else if (_loading || waiting || player.buffering)
            const Center(
              child: SizedBox(
                width: 34,
                height: 34,
                child: CircularProgressIndicator(strokeWidth: 3),
              ),
            ),
          // 触控层：顶栏 + 中央三钮 + 底栏（照点播详情页截图
          // 那套排：顶右旋转/全屏，底左倍速、线路，底右全屏）。
          // 隐藏时只留底部频道名小字（_nowPlaying）。
          if (channel != null && _playerError == null && _controlsVisible)
            _touchControls(channel)
          else if (channel != null && _playerError == null)
            Align(
              alignment: Alignment.bottomCenter,
              child: _nowPlaying(channel),
            ),
        ],
      ),
    );
  }

  /// 直播触控层：每个钮都接真功能（倍速真变速、静音真调
  /// 音量、铺满真裁剪、线路真切线），不摆假钮；点播的字幕/
  /// 选集在直播没有对应物，不硬凑。
  Widget _touchControls(LiveChannel channel) {
    final favourite = _store.isFavourite(channel.key);
    return Stack(
      key: const ValueKey('live-touch-controls'),
      fit: StackFit.expand,
      children: [
        // 顶栏：频道号+名，右收藏/睡眠/旋转（全屏只留底栏一个）。
        Align(
          alignment: Alignment.topCenter,
          child: DecoratedBox(
            decoration: const BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Color(0xB3000000), Color(0x00000000)],
              ),
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 4, 18),
              child: Row(
                children: [
                  Text(
                    _numberFor(_index, channel),
                    style: const TextStyle(
                      color: Color(0xB3FFFFFF),
                      fontSize: 12,
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      channel.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  _controlIcon(
                    key: const ValueKey('live-control-favourite'),
                    icon: favourite
                        ? Icons.star_rounded
                        : Icons.star_border_rounded,
                    color: favourite ? moyiGold : Colors.white,
                    tooltip: favourite ? '取消收藏' : '收藏频道',
                    onPressed: () {
                      unawaited(_store.toggleFavourite(channel));
                      _showControls();
                    },
                  ),
                  _controlIcon(
                    key: const ValueKey('live-sleep-timer'),
                    icon: Icons.bedtime_outlined,
                    tooltip: _sleepTimer.active
                        ? '睡眠定时 · ${_sleepTimer.label}'
                        : '睡眠定时',
                    onPressed: () => unawaited(_showSleepTimer()),
                  ),
                  _controlIcon(
                    key: const ValueKey('live-control-rotate'),
                    icon: Icons.screen_rotation_alt_rounded,
                    tooltip: '旋转与全屏',
                    onPressed: () => unawaited(_openFullscreen()),
                  ),
                ],
              ),
            ),
          ),
        ),
        // 中央三钮：上一频道 / 播放暂停 / 下一频道。
        Center(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _controlIcon(
                key: const ValueKey('live-control-prev'),
                icon: Icons.skip_previous_rounded,
                size: 34,
                tooltip: '上一频道',
                onPressed: _channels.length > 1 ? () => _stepChannel(-1) : null,
              ),
              const SizedBox(width: 28),
              DecoratedBox(
                decoration: const BoxDecoration(
                  color: Color(0x66000000),
                  shape: BoxShape.circle,
                ),
                child: _controlIcon(
                  key: const ValueKey('live-control-play'),
                  icon: _playing
                      ? Icons.pause_rounded
                      : Icons.play_arrow_rounded,
                  size: 44,
                  tooltip: _playing ? '暂停播放' : '开始播放',
                  onPressed: () => unawaited(_togglePlay()),
                ),
              ),
              const SizedBox(width: 28),
              _controlIcon(
                key: const ValueKey('live-control-next'),
                icon: Icons.skip_next_rounded,
                size: 34,
                tooltip: '下一频道',
                onPressed: _channels.length > 1 ? () => _stepChannel(1) : null,
              ),
            ],
          ),
        ),
        // 底栏：倍速 / 线路 / 静音 / 铺满 / 刷新 / 全屏。
        Align(
          alignment: Alignment.bottomCenter,
          child: DecoratedBox(
            decoration: const BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.bottomCenter,
                end: Alignment.topCenter,
                colors: [Color(0xB3000000), Color(0x00000000)],
              ),
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(8, 18, 4, 2),
              child: Row(
                children: [
                  TextButton(
                    key: const ValueKey('live-control-rate'),
                    style: TextButton.styleFrom(
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      minimumSize: const Size(0, 40),
                    ),
                    onPressed: () => unawaited(_showSpeedPicker()),
                    child: Text(
                      '${_rate == _rate.roundToDouble() ? _rate.toStringAsFixed(1) : _rate}x',
                      style: const TextStyle(fontSize: 14),
                    ),
                  ),
                  TextButton(
                    key: const ValueKey('live-control-route'),
                    style: TextButton.styleFrom(
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      minimumSize: const Size(0, 40),
                    ),
                    onPressed: () => unawaited(_selectRouteFromControls()),
                    child: Text(
                      channel.urls.length > 1
                          ? '线路 ${_route + 1}/${channel.urls.length}'
                          : '线路',
                      style: const TextStyle(fontSize: 14),
                    ),
                  ),
                  const Spacer(),
                  _controlIcon(
                    key: const ValueKey('live-control-mute'),
                    icon: _muted
                        ? Icons.volume_off_rounded
                        : Icons.volume_up_rounded,
                    tooltip: _muted ? '取消静音' : '静音',
                    onPressed: _toggleMuted,
                  ),
                  _controlIcon(
                    key: const ValueKey('live-control-fill'),
                    icon: _fillScreen
                        ? Icons.fit_screen_rounded
                        : Icons.aspect_ratio_rounded,
                    tooltip: _fillScreen ? '完整显示' : '铺满画面',
                    onPressed: _toggleFill,
                  ),
                  _controlIcon(
                    key: const ValueKey('live-control-refresh'),
                    icon: Icons.refresh_rounded,
                    tooltip: '重新连接',
                    onPressed: () {
                      unawaited(_loadInline(_index));
                      _showControls();
                    },
                  ),
                  _controlIcon(
                    key: const ValueKey('live-control-fullscreen'),
                    icon: Icons.fullscreen_rounded,
                    tooltip: '全屏',
                    onPressed: () => unawaited(_openFullscreen()),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _controlIcon({
    required Key key,
    required IconData icon,
    required String tooltip,
    required VoidCallback? onPressed,
    double size = 24,
    Color color = Colors.white,
  }) {
    return IconButton(
      key: key,
      visualDensity: VisualDensity.compact,
      tooltip: tooltip,
      onPressed: onPressed,
      icon: Icon(icon, size: size, color: color),
    );
  }

  /// 触控层隐藏时的底部频道名小字（按钮都在触控层里）。
  Widget _nowPlaying(LiveChannel channel) {
    return DecoratedBox(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.bottomCenter,
          end: Alignment.topCenter,
          colors: [Color(0xB3000000), Color(0x00000000)],
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 16, 4, 4),
        child: Row(
          children: [
            Text(
              _numberFor(_index, channel),
              style: const TextStyle(
                color: Color(0xB3FFFFFF),
                fontSize: 12,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
            const SizedBox(width: 10),
            Flexible(
              child: Text(
                channel.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            if (channel.subtitle.isNotEmpty) ...[
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  channel.subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Color(0xB3FFFFFF),
                    fontSize: 12,
                  ),
                ),
              ),
            ] else
              const Spacer(),
            if (channel.urls.length > 1)
              Text(
                '线路 ${channel.urls.length}',
                style: const TextStyle(color: Color(0xB3FFFFFF), fontSize: 12),
              ),
          ],
        ),
      ),
    );
  }

  Widget _panel() => Column(
    children: [
      _infoCards(),
      if (_importError != null)
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Text(
            _importError!,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        ),
      Expanded(child: _lists()),
    ],
  );

  /// 播放区下方瘦信息行（魔蚁定版版式）：整行钉死 60 高，左槽
  /// 实时预览帧（频道号只作小角标叠在帧一角）、中卡「正在播放 /
  /// 即将播放」两行小字、右端 52 宽切源小方钮（点开现有选源
  /// 弹窗，弹窗样子用法不动）。
  /// 节目名口径：当前源带节目单（epg）且对得上台时，两行优先
  /// 显示真节目名（nowNext 按 tvg-id 优先、显示名兜底）；没有
  /// 节目单、对不上台或还没加载完时回落——正在=当前频道标题
  /// （subtitle 是另一份真实信息且与标题不同才拼在后面）、
  /// 即将=列表里下一条频道标题，没有下一条才「暂无节目信息」。
  /// 绝不编节目名。点中卡：对得上节目单才开节目单弹层；
  /// 对不上不给假入口（点按无反应）——频道信息弹层已随顶栏
  /// 一并撤掉（魔蚁版式口径，2026-11-26）。
  Widget _infoCards() {
    final channel = _channel;
    final number = channel == null ? '--' : _numberFor(_index, channel);
    final guide = _epgGuide;
    final hit = guide != null && channel != null
        ? guide.nowNext(channel, DateTime.now())
        : null;
    final matched =
        guide != null &&
        channel != null &&
        guide.programmesFor(channel).isNotEmpty;
    final now = hit?.now != null
        ? hit!.now!.title
        : channel == null
        ? '暂无节目信息'
        : channel.subtitle.isNotEmpty && channel.subtitle != channel.title
        ? '${channel.title} · ${channel.subtitle}'
        : channel.title;
    final next = matched
        ? hit?.next?.title ?? '暂无节目信息'
        : channel != null && _index + 1 < _channels.length
        ? _channels[_index + 1].title
        : '暂无节目信息';
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 4),
      child: SizedBox(
        height: 60,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(flex: 20, child: _infoPreviewSlot(channel, number)),
            const SizedBox(width: 6),
            Expanded(
              flex: 75,
              child: Material(
                key: const ValueKey('live-epg-card'),
                color: moyiDarkCardFill,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                  side: BorderSide(color: moyiDarkCardBorder),
                ),
                child: InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: channel == null || !matched
                      ? null
                      : () => _showProgrammeSheet(channel),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Text(
                          '正在播放：$now',
                          key: const ValueKey('live-epg-now'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12,
                          ),
                        ),
                        Divider(color: moyiDarkCardBorder, height: 4),
                        Text(
                          '即将播放：$next',
                          key: const ValueKey('live-epg-next'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 6),
            // 刷剧直播与站点平铺一排（用户 2026-12-18 23:15
            // 截图令：不好看，刷剧看看能不能和站点平铺一排）：
            // 两钮同宽 52、与信息行同高 60、同卡面同圆角，
            // 图标同尺寸、文字同基线对齐，不再站点下方小钮。
            _infoActionButton(
              cardKey: const ValueKey('live-shuaju-card'),
              buttonKey: const ValueKey('live-shuaju-button'),
              icon: Icons.swipe_vertical_rounded,
              label: '刷剧直播',
              labelFontSize: 10,
              onTap: _channels.isEmpty
                  ? null
                  : () => unawaited(_openFullscreen(shuajuLive: true)),
            ),
            const SizedBox(width: 6),
            // 切源钮：信息行右侧电视图标钮（线路列上方那个），
            // 与刷剧直播同宽 52、与行同高 60；图标下加「站点」
            // 两字（2026-12-14 用户补令：站点加在这个图标上，
            // 不是悬浮 + 按钮）。
            _infoActionButton(
              cardKey: const ValueKey('live-source-card'),
              buttonKey: const ValueKey('live-source-button'),
              icon: Icons.tv_rounded,
              label: '站点',
              labelFontSize: 12,
              onTap: _pickSource,
            ),
          ],
        ),
      ),
    );
  }

  /// 信息行右侧动作钮（刷剧直播/站点共用）：同宽 52、随行
  /// 拉满 60 高、同卡面圆角边框，图标 20 + 文字居中对齐，
  /// 两钮平铺一排版式完全一致，只差图标与字数（四字标签
  /// 字号略小防溢出，基线仍对齐）。
  Widget _infoActionButton({
    required Key cardKey,
    required Key buttonKey,
    required IconData icon,
    required String label,
    required double labelFontSize,
    required VoidCallback? onTap,
  }) {
    return SizedBox(
      width: 52,
      child: Material(
        key: cardKey,
        color: moyiDarkCardFill,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(color: moyiDarkCardBorder),
        ),
        child: InkWell(
          key: buttonKey,
          borderRadius: BorderRadius.circular(10),
          onTap: onTap,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, color: Colors.white, size: 20),
              const SizedBox(height: 2),
              Text(
                label,
                maxLines: 1,
                softWrap: false,
                style: TextStyle(
                  color: Colors.white,
                  fontSize: labelFontSize,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 信息行左槽：实时预览帧。与上方播放区同一个 NativePlayer 的
  /// 纹理再挂一个 Texture 组件共用同一 textureId（Flutter 层已
  /// 验可共存，见 test/live_dual_texture_test.dart；真机双面出画
  /// 待手机验）。画面完整显示不裁剪（Center + AspectRatio 保
  /// 比例）。频道号不另占卡，只以左上角小角标叠在帧上。无纹理/
  /// 未起播/报错时落占位：黑底 + 「实时预览」+ 频道名。
  Widget _infoPreviewSlot(LiveChannel? channel, String number) {
    final player = _player;
    final texture = player?.textureId;
    final showFrame = texture != null && _playerError == null;
    return Container(
      key: const ValueKey('live-info-preview'),
      decoration: BoxDecoration(
        color: Colors.black,
        borderRadius: BorderRadius.circular(10),
      ),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (showFrame)
            Center(
              child: AspectRatio(
                aspectRatio: player!.displayAspectRatio,
                child: RotatedBox(
                  quarterTurns: player.videoRotationCorrection ~/ 90,
                  child: Texture(
                    key: const ValueKey('live-info-preview-texture'),
                    textureId: texture,
                  ),
                ),
              ),
            )
          else
            Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text(
                      '实时预览',
                      style: TextStyle(color: Color(0xFF8B8F99), fontSize: 9),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      channel?.title ?? '未选择频道',
                      textAlign: TextAlign.center,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Color(0xFF8B8F99),
                        fontSize: 9,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          if (showFrame && player?.buffering == true)
            const Center(
              child: SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: Colors.white,
                ),
              ),
            ),
          if (channel != null)
            Positioned(
              left: 4,
              top: 4,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: .55),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  number,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 10,
                    fontWeight: FontWeight.bold,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _lists() {
    // 三列网格 + 悬浮导入「+」：刷新行已按用户 2026-11-27 09:06
    // 令整行删除（钮和那节空白一起收掉，手动刷新方法随之删除），
    // 网格直接顶到信息行下方、上移补位。
    // 「+」钉在当前频道最后一条线路格下沿之下的右侧（用户令
    // 「放到线路下面」）：线路格底边自网格顶部量 = 顶 padding 2
    // + 行高 42 × (线路数 − 1) + 行上 padding 2 + 格高 38，即
    // 42 × 线路数，再留 4 间隔 → top = 42 × 线路数 + 4。
    // 只有一条线路时正落在「线路1」那一行下方（top 46），与令
    // 一致；多条线路时跟到最后一条线路下方，不压任何线路格；
    // 它正下方的线路列格位必然是空的（线路只占前线路数行）。
    // 独立层，列表滚动不动它；无线路（未选频道）时 top 4 贴网格
    // 右上角，那里同样没有线路格。
    final lineCount = _channel?.urls.length ?? 0;
    return Stack(
      children: [
        Positioned.fill(child: _channelPane()),
        Positioned(
          right: 12,
          top: 42.0 * lineCount + 4,
          child: _importButton(),
        ),
      ],
    );
  }

  /// 悬浮导入钮：纯「+」圆钮（2026-12-14 用户补令：「站点」
  /// 两字加在线路上面电视图标钮上，这个 + 恢复纯 +），点开
  /// 导入菜单（本地文件 / 远程链接）。底色 moyiPurple 在红色
  /// 主题是黄色，图标走 onAccent 深色，黄底白图标看不清。
  Widget _importButton() {
    return Material(
      key: const ValueKey('live-import-add'),
      color: moyiPurple,
      shape: const CircleBorder(),
      elevation: 4,
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: () => unawaited(_showImportMenu()),
        child: SizedBox(
          width: 40,
          height: 40,
          child: Icon(Icons.add, color: moyiOnAccentNow, size: 22),
        ),
      ),
    );
  }

  Widget _channelPane() {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    final error = _error;
    if (error != null && _channels.isEmpty) {
      // 源级失败（分类都没拉到）与分类级失败共用这里：源级失败重试
      // 整个源，分类级失败重试当前分类。
      final sourceFailed = _group != _favouritesId && _platforms.isEmpty;
      return LiveStatusPanel(
        title: sourceFailed ? '${_source.name} 直播源暂时不可用' : '这个分类暂时不可用',
        message: error,
        icon: Icons.wifi_off_rounded,
        // 重试真重装源：分类表+频道整程重拉（保留当前分类），
        // 不只重拉同一个空分类。
        onRetry: () => unawaited(_loadPlatforms(keepGroup: _group)),
      );
    }
    if (_channels.isEmpty) {
      return LiveStatusPanel(
        title: _group == _favouritesId ? '还没有收藏频道' : '没有可用频道',
        message: _group == _favouritesId
            ? '频道格长按即可收藏，或起播后点画面上的星标。'
            : '可以切换其他分类或直播源。',
        icon: Icons.live_tv_rounded,
        onRetry: _group == _favouritesId
            ? null
            : () => unawaited(_loadPlatforms(keepGroup: _group)),
      );
    }
    return _grid();
  }

  /// 三列胶囊（魔蚁定版版式）：分组 / 频道 / 线路三列同排、同一
  /// 个 ListView 一起滚、占满全宽（flex 25 / 44 / 26，按修仙版
  /// 页面宽度适配），格高 38、圆角 8（2026-12-27 用户追加
  /// 频道显示缩小一点）；行数取三列最长，短的列
  /// 空着。选中格底走主题令牌渐变、字走 onAccent 深色
  /// （黄底黄字看不见，2026-12-14 用户截图定根）。
  /// 频道列随同一个 ListView 上下滑动；
  /// 滑到底续载（本地翻页 + 片库远端续页，触发点随列表迁移到
  /// 这里）。线路列是当前频道的线路：只有直连型源（pingtai /
  /// list）可点，点按即切播当前频道该线路；api 型源只展示。
  Widget _grid() {
    final entries = _entries;
    final visible = _channels;
    final current = _channel;
    final lineCount = current?.urls.length ?? 0;
    final multiRoute =
        _source.protocol == LiveProtocol.pingtai ||
        _source.protocol == LiveProtocol.list;
    var rows = entries.length;
    if (visible.length > rows) rows = visible.length;
    if (lineCount > rows) rows = lineCount;
    return NotificationListener<ScrollNotification>(
      onNotification: (notification) {
        if (notification.metrics.extentAfter < 600 &&
            _hasMore &&
            _group != _favouritesId) {
          _loadMore();
        }
        return false;
      },
      child: ListView.builder(
        key: const ValueKey('live-channel-list'),
        controller: _gridScroll,
        padding: const EdgeInsets.fromLTRB(12, 2, 12, 6),
        itemCount: rows,
        itemBuilder: (context, index) {
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Row(
              children: [
                Expanded(flex: 25, child: _groupCell(entries, index)),
                const SizedBox(width: 4),
                Expanded(
                  flex: 44,
                  child: _channelCell(visible, current, index),
                ),
                const SizedBox(width: 4),
                Expanded(
                  flex: 26,
                  child: _lineCell(index, lineCount, multiRoute),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _gridCell({required bool selected, required Widget child}) =>
      Container(
        height: 38,
        alignment: Alignment.center,
        padding: const EdgeInsets.symmetric(horizontal: 4),
        decoration: BoxDecoration(
          gradient: selected ? moyiSelectedGradient : null,
          color: selected ? null : moyiDarkCardFill,
          border: selected ? null : Border.all(color: moyiDarkCardBorder),
          borderRadius: BorderRadius.circular(8),
        ),
        child: child,
      );

  // 选中格底是 selected→accent 渐变，字色必须走 onAccent
  // （2026-12-14 用户截图：红色主题选中底黄、字也金黄，
  // 黄底黄字看不见）。moyiGold 与 accent 同源，压选中底
  // 必然同色，禁止再用。
  TextStyle _gridCellText(bool selected) => TextStyle(
    fontSize: 12,
    fontWeight: selected ? FontWeight.w700 : FontWeight.w400,
    color: selected ? moyiOnAccentNow : moyiBodyOnDark,
  );

  Widget _groupCell(
    List<({String id, String name, int count})> entries,
    int index,
  ) {
    if (index >= entries.length) return const SizedBox(height: 38);
    final entry = entries[index];
    final selected = entry.id == _group;
    final label = entry.id == _favouritesId && entry.count > 0
        ? '${entry.name}（${entry.count}）'
        : entry.name;
    return InkWell(
      key: ValueKey('live-group-${entry.id}'),
      onTap: () => unawaited(_loadChannels(entry.id, userPicked: true)),
      child: _gridCell(
        selected: selected,
        child: Text(
          label,
          textAlign: TextAlign.center,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: _gridCellText(selected),
        ),
      ),
    );
  }

  Widget _channelCell(
    List<LiveChannel> visible,
    LiveChannel? current,
    int index,
  ) {
    if (index >= visible.length) return const SizedBox(height: 38);
    final channel = visible[index];
    final selected = identical(channel, current);
    final favourite = _store.isFavourite(channel.key);
    return InkWell(
      key: ValueKey('live-channel-$index'),
      onTap: () {
        final original = _channels.indexOf(channel);
        if (original >= 0) _selectChannel(original);
      },
      // 2026-12-03 用户令「直播要添加频道收藏功能」：频道格直接长按
      // 就能收藏/取消收藏，不用先切到那个频道再点画面上的星标。
      onLongPress: () => unawaited(_toggleChannelFavourite(channel)),
      // 频道格只剩频道名一个 Text：源名不重复显示（源名只在切换
      // 弹窗与报错标题里出现；2026-11-24 用户令）。已收藏的格名
      // 前挂一颗金星，收藏态在列表里一眼可见。
      child: _gridCell(
        selected: selected,
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            if (favourite) ...[
              Icon(
                Icons.star_rounded,
                size: 11,
                // 选中格黄底上金星同色看不见，随字走 onAccent。
                color: selected ? moyiOnAccentNow : moyiGold,
              ),
              const SizedBox(width: 2),
            ],
            Flexible(
              child: Text(
                channel.title,
                textAlign: TextAlign.center,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: _gridCellText(selected),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 频道格长按收藏/取消收藏（列表内直接收藏，不必先起播）。
  Future<void> _toggleChannelFavourite(LiveChannel channel) async {
    final wasFavourite = _store.isFavourite(channel.key);
    await _store.toggleFavourite(channel);
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        duration: const Duration(seconds: 1),
        content: Text(
          wasFavourite ? '已取消收藏：${channel.title}' : '已收藏：${channel.title}',
        ),
      ),
    );
  }

  /// 线路格：与分组/频道同款胶囊。api 型源的线路走接口解析、
  /// 切线重播没有意义，只展示不挂点按（key 也不挂，魔蚁同口径）。
  Widget _lineCell(int index, int lineCount, bool multiRoute) {
    if (index >= lineCount) return const SizedBox(height: 38);
    final selected = multiRoute && index == _route;
    final cell = _gridCell(
      selected: selected,
      child: Text(
        '线路${index + 1}',
        textAlign: TextAlign.center,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: _gridCellText(selected),
      ),
    );
    if (!multiRoute) return cell;
    return InkWell(
      key: ValueKey('live-line-$index'),
      onTap: () => _selectRoute(index),
      child: cell,
    );
  }
}
