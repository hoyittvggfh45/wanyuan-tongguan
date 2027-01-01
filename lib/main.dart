import 'services/app_variant.dart';
import 'services/shell_only.dart';
import 'auth/auth_gate.dart';
import 'security/hardening.dart';
import 'auth/tg_group_auth.dart';
import 'auth/tg_group_auth_page.dart';
import 'services/audio_downloader.dart';
import 'hiker/hiker_sites.dart';
import 'widgets/desktop_app_frame.dart';
import 'widgets/arc_bottom_nav_bar.dart';
import 'widgets/grouped_bottom_nav_bar.dart';
import 'widgets/reader/reader_material_localizations.dart';
import 'widgets/system_insets_scope.dart';
import 'services/native_player.dart';
import 'services/desktop_platform.dart';
import 'services/display_refresh_rate.dart';
import 'services/drama_detail_cache.dart';
import 'services/drama_site_content.dart';
import 'services/midnight_gate.dart';
import 'services/drama_sites.dart';
import 'services/web_page_fetch.dart';
import 'services/net_resilience.dart';
import 'services/platform_channel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter/services.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_lucide/flutter_lucide.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: deprecated_member_use
import 'package:sqflite/sqflite.dart' show Sqflite, SqfliteOptions;
import 'package:hive_ce_flutter/hive_flutter.dart';

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'pages/home_page.dart';
import 'pages/audio_page.dart';
import 'pages/cached_books_page.dart';
import 'pages/drama_page.dart';
import 'pages/library_page.dart';
import 'pages/live_page.dart';
import 'pages/mine_page.dart';
import 'actress/actress_nvku_page.dart';
import 'actress/actress_adapter_repository.dart';
import 'actress/actress_adapter_store.dart';
import 'actress/actress_mytv_bind.dart';
import 'actress/import_job_service.dart';
import 'cloud_drive/pan_scrape_auto_queue.dart';
import 'cloud_drive/cloud_tab_page.dart';
import 'widgets/xp/import_progress_mini_bar.dart';
import 'widgets/music_mini_player_host.dart';
import 'services/music_mini_player.dart';
import 'widgets/xp/minimized_windows.dart';
import 'widgets/startup_gate.dart';
import 'pages/bottom_nav_manage_page.dart';
import 'pages/ds_plugin_page.dart';
import 'services/ds_binary_plugin.dart';
import 'services/ds_server_plugin.dart';
import 'services/fxp/plugin_market_store.dart';
import 'services/actress_plugin_host.dart';
import 'services/module_role.dart';
import 'services/vpm_module.dart';
import 'services/app_log.dart';
import 'services/builtin_site_update.dart';
import 'services/hot_update.dart';
import 'services/logging/application_exit_info.dart';
import 'services/bottom_nav_prefs.dart';
import 'services/app_skin.dart';
import 'services/page_purify.dart';
import 'services/app_theme.dart';
import 'services/audio_download_store.dart';
import 'services/audio_floating_routes.dart';
import 'services/drama_cache_preferences.dart';
import 'services/episode_still_preferences.dart';
import 'services/audio_preferences.dart';
import 'services/player_preferences.dart';
import 'services/player_layout_preferences.dart';
import 'services/backend_service.dart';
import 'services/digg_store.dart';
import 'services/drama_channel_preferences.dart';
import 'services/drama_download_store.dart';
import 'services/drama_downloader.dart';
import 'services/fair_memory.dart';
import 'services/connectivity_status.dart';
import 'services/builtin_core_mode.dart';
import 'services/builtin_site_modules.dart';
import 'services/home_feed_cache.dart';
import 'services/section_refresh_gate.dart';
import 'services/hongguo_identity.dart';
import 'services/hongguo_route_sync.dart';
import 'services/library_store.dart';
import 'services/rank_cache.dart';
import 'services/player_style_config.dart';
import 'services/live_sources.dart';
import 'services/site_library.dart';
import 'services/source_registry.dart';
import 'services/idj_plugin_store.dart';
import 'services/hope_plugin.dart';
import 'services/idj_runtime.dart';
import 'services/jar_bridge.dart';
import 'services/zakatv_builtin.dart';
import 'services/short_series_font_scale.dart';
import 'services/playlet_share.dart';
import 'services/poster_cache.dart';
import 'services/actress_fav_store.dart';
import 'services/shelf_store.dart';
import 'services/follow_store.dart';
import 'services/watch_stats_store.dart';
import 'services/swipe_guide_store.dart';
import 'services/local_media_proxy.dart';
import 'services/local_proxy_preferences.dart';
import 'services/local_proxy_route.dart';
import 'services/system_proxy.dart';
import 'actress/actress_nav_avatar.dart';
import 'widgets/editable_bottom_nav_bar.dart';
import 'widgets/external_intake_presenter.dart';
import 'widgets/mounted_refill_notice_presenter.dart';
import 'widgets/site_detect_report.dart';
import 'widgets/lazy_indexed_stack.dart';
import 'widgets/home/home_design.dart';
import 'widgets/series_detail/moyi_detail_theme.dart';

Future<void> main() async {
  // 绑定初始化与 runApp 必须处在同一个 Zone：此前 `ensureInitialized` 在
  // Zone 外、`runApp` 在 `runZonedGuarded` 里，Flutter 每次冷启动都会断言
  // 「Zone mismatch」并把它当成框架异常抛出来（真机 app.log 每次启动一条
  // `[E] framework: Zone mismatch`，2026-10-25），把真正的异常淹没在启动
  // 噪声里。因此整条启动流程收进同一个受保护的 Zone。
  await runZonedGuarded(() async {
    WidgetsFlutterBinding.ensureInitialized();
    // 解码图缓存封顶（2026-12-22 闲置闪退反馈）：默认无字节
    // 上限，多页常驻轮播换图持续涨；封面按卡解码，48MB 足够。
    PaintingBinding.instance.imageCache.maximumSizeBytes = 48 << 20;
    PaintingBinding.instance.imageCache.maximumSize = 300;
    // 构建异常兜底页：release 默认 ErrorWidget 灰白空块=白屏观感。
    ErrorWidget.builder = startupErrorWidget;
    // 首帧先行（12.95 白屏定根）：旧版 runApp 前串行 await 鉴权
    // 拉取，源站被删/限流时白屏约 30~50 秒。先画启动页，装配
    // 在 StartupGate 后跑，失败显错误与重试，永不白屏。
    runApp(
      StartupGate(
        boot: _bootOnce,
        child: const ProviderScope(child: FqApp()),
      ),
    );
  }, (error, stack) => AppLog.e('zone', '未捕获异步异常', error: error, stack: stack));
}

/// 启动装配单飞：StartupGate 与本地数据装载共用同一程，
/// 界面先挂、装配后台跑（2026-12-22 用户令启动直接进
/// 界面）；失败清掉单飞，错误页/横幅重试真重跑。
Future<void>? _bootFuture;
Future<void> _bootOnce() {
  final running = _bootFuture;
  if (running != null) return running;
  final future = _bootSequence();
  _bootFuture = future;
  unawaited(
    future.then<void>(
      (_) {},
      onError: (_) {
        if (identical(_bootFuture, future)) _bootFuture = null;
      },
    ),
  );
  return future;
}

/// 启动装配（后台执行，主界面已先挂载）：每步带超时，
/// 任何一步死等都进错误页重试，不再白屏、不挡界面。
Future<void> _bootSequence() async {
  // TG 鉴权状态最先后台判定：界面先行后，未绑定/锁定时
  // 鉴权页要尽快盖上，不让主界面先露一截；已绑定缓存
  // 凭证判定只是读偏好，很快。本地数据装载里还会再调
  // 一次同口径（幂等，联网复查有单飞合并）。
  unawaited(() async {
    try {
      await TgGroupAuth.instance.ensureStartupState().timeout(
        const Duration(seconds: 8),
      );
    } catch (_) {}
  }());
  // sqflite 线程池扩 8（12.90 定根）：必须在任何开库之前设；
  // 失败/超时不挡启动（退回单线程老行为）。
  try {
    await Sqflite.devSetOptions(
      // ignore: deprecated_member_use
      SqfliteOptions()..androidThreadCount = 8,
    ).timeout(const Duration(seconds: 3));
  } catch (_) {}
  // 网络容灾（DoH）先装再跑鉴权，失败不挡。
  try {
    await NetResiliencePreferences.instance.load().timeout(
      const Duration(seconds: 3),
    );
    HttpOverrides.global = ResilientHttpOverrides();
  } catch (_) {}
  // 热更新补丁包资产覆盖/目标版先登记，鉴权与站点库读
  // 资产时覆盖层才生效（超时不挡启动，包内资产兜底）。
  try {
    await HotUpdateService.instance.prime().timeout(const Duration(seconds: 2));
  } catch (_) {}
  // 鉴权门（包名/签名自检 → 解密核心，本地运算无联网）：
  // 通道死等超时进错误页重试，不白屏；判定篡改直接退出。
  final auth = await AuthGate.instance.enforce().timeout(
    const Duration(seconds: 10),
    onTimeout: () => throw TimeoutException('鉴权自检超时'),
  );
  if (auth.verdict == AuthVerdict.retryable) {
    // 通道未就绪/读数为空：进启动错误页可重试，不按改包闪退
    // （149卡完了还闪退定根之一）。
    throw StateError('鉴权自检暂时不可用（${auth.channelState}），点重试');
  }
  if (!auth.allowed) {
    await AuthGate.instance.killProcess();
  }
  TgGroupAuth.instance.onUnlocked = () {
    unawaited(BuiltinSiteModules.load());
  };
  TgGroupAuth.instance.armExitDeadline(
    onExpire: () => unawaited(AuthGate.instance.killProcess()),
  );
  // 首启分阶段重构（2026-12-18 用户令重构，149卡死闪退
  // 热补丁打不进去）：阶段1首屏壳(StartupGate已绘)→阶段2
  // 鉴权(上方)→阶段3后台装载。热补丁检查提前到鉴权后
  // 立即跑，不等站点库/女优库/检测装载，装载再卡补丁也
  // 能先下载；下载完弹窗由 HotUpdatePresenter 首帧绑定接。
  unawaited(() async {
    try {
      await HotUpdateService.instance.pollPushSignal();
      await HotUpdateService.instance.checkAutomatically();
    } catch (error, stack) {
      AppLog.w('main', '首启热更新检查失败，定时轮询兜底', error: error, stack: stack);
    }
  }());
  // 运行时装配全后台：失败只记日志，绝不挡主界面挂载。
  unawaited(() async {
    try {
      await _prepareRuntime().timeout(const Duration(seconds: 15));
    } catch (error, stack) {
      AppLog.e('main', '启动装配失败，继续挂载界面', error: error, stack: stack);
    }
  }());
  unawaited(ImportJobService.instance.ensureStartupChecked());
  unawaited(PanScrapeAutoBootstrap.startIfEnabled());
}

/// `runApp` 之前的运行时装配：桌面窗口回调、应用内日志、分享与 Rust 日志的桥。
/// 这些都不决定界面能不能起来，所以失败只记日志（见 [main]）。
Future<void> _prepareRuntime() async {
  if (isWindowsDesktop) await DesktopPlatform.instance.initialize();
  // 应用内日志：接管 debugPrint 与 FlutterError.onError，未处理异步异常由
  // [main] 的 runZonedGuarded 捕获；文件持久化异步开启，失败只退回内存模式。
  AppLog.instance.install();
  unawaited(AppLog.instance.startPersistence());
  unawaited(
    ApplicationExitDiagnostics().collect().then(
      AppLog.instance.restoreExitHistory,
    ),
  );
  // 书架/收藏点开站内条目要用的目录落盘缓存：冷启动读回内存，
  // 之后点开立刻能开页（上游刷新退到后台）。文件读失败不影响启动。
  // 后台读回不挡首屏（2026-12-18 录屏首启慢）：鉴权页/主
  // 界面先出，目录缓存读好点开即用，没读好点开按需再取。
  unawaited(() async {
    try {
      await DramaSiteDetailCache.instance.hydrate();
    } catch (error, stack) {
      AppLog.w('main', '目录缓存读回失败，点开时按需再取', error: error, stack: stack);
    }
  }());
  // 启动就自动生成 MYTV/db 与 MYTV/m3u（2026-11-24 用户令，魔蚁 v63
  // 同款）：以前只在进演员库时才建目录，不进演员库文件夹就一直没有；
  // 启动先建一次，不等启动、不抛错，没权限时等用户授权后点“重新绑定”再建。
  if (Platform.isAndroid) {
    unawaited(ActressMytvBind.ensureFoldersAtStartup());
  }
  // 红果匿名身份的真机型号：启动早期经设备通道取一次送达身份
  // 层（fqapp/reader 的 deviceInfo），赶在身份服务首次校验前。
  // fail-soft：取不到/超时就退化档案池，不等启动；异步补达的
  // 真值只影响下一次身份校验，不动已定格的在播身份。
  unawaited(primeHongguoDeviceModel());
  // 红果线路/协议同步：启动只装缓存（线路缓存为空才补拉一次），
  // 正常播放不联网；播放失败才由各链回调补拉（10 分钟节流）。
  unawaited(HongguoRouteSync.shared.ensureInitialized());
  // 短剧分享的「系统分享」走 Android 的 Intent.ACTION_SEND
  //（官方同一条路径）。桥不可用时 PlayletShare 自动降级为复制链接，
  // 不会把失败说成成功。
  // 插件回 false 表示没能调起选择器（没有可分享的应用），必须原样返回：
  // 「调不起来」与「已分享」是两件事。
  SharePlusLite.handler = ({required title, required text}) async {
    final launched = await const AppMethodChannel(
      'fqapp/share',
    ).invokeMethod<bool>('shareText', {'title': title, 'text': text});
    return launched ?? false;
  };
  // Rust 核心日志的读取入口：日志页「Rust」视图读 runtime_dir/rust.log。
  // 核心只在 Android 落盘（桌面/测试构建不装 logger），读不到时页面给空态。
  RustLogSource.reader = BackendService.instance.readRustLog;
  if (isWindowsDesktop) {
    DesktopPlatform.instance.beforeClose = () async {
      DramaDownloader.instance.pauseAll();
      AudioDownloader.instance.pauseAll();
      await FairMemoryService.instance.flushForExit();
      try {
        await NativePlayer.pauseOthers();
      } catch (error, stack) {
        // 退出路径继续往下走，但失败要留痕：否则「关闭后还有声音」无从查起。
        AppLog.w('exit', '退出前暂停播放器失败', error: error, stack: stack);
      }
      try {
        await BackendService.instance.stop();
      } catch (error, stack) {
        AppLog.w('exit', '退出前停止后端失败', error: error, stack: stack);
      }
      await Hive.close();
    };
  }
}

Future<void> _initializeLocalData() async {
  // 承重：鉴权门跑完才有 boot（它解锁出来的启动配置）。删掉鉴权调用 /
  // 鉴权没通过，这里直接抛，本地数据不初始化、主界面起不来——
  // 验证不是「弹个提示后面照常进」，是主界面初始化真的依赖它。
  AuthGate.instance.requireBoot();
  await Hive.initFlutter();
  // 以下初始化互相独立（各开各的 box / 各读各的配置），串行等只会把
  // 磁盘 I/O 叠加到冷启动里；并行发起，失败语义与串行时一致：必需项
  // （书架/历史）失败仍使启动失败，可选项各自吞错退化。
  Future<void> optional(Future<void> Function() run) async {
    try {
      await run();
    } catch (error, stack) {
      // 可选项失败时启动照常继续，但必须留下可检索的记录，否则一个永远
      // 打不开的可选 box 会以「某功能默默不生效」的形式表现出来。
      AppLog.w('startup', '可选本地数据初始化失败，已跳过', error: error, stack: stack);
    }
  }

  // 内置站点模块清单（`assets/builtin_sites/modules.json`）：内置站表、分类、
  // 所在区、走哪条桥全在清单里（2026-12-07 用户令：站点从核心摘出来，
  // 可卸载 / 可安装）。必须在任何页面读 `dramaSites` 之前装好——读不到时
  // 模块层回空表，`drama_sites.dart` 用极小兜底表顶上，不挡启动。
  // 内置核心模式（默认空壳只番茄红果，市场装核心包全开）：
  // 必须在读站表前定模式，否则首帧会把摘除站露出来。
  // 分阶段降级：每步带超时，失败退默认值继续，任一环节
  // 卡住不拖死首屏（150重构）。
  await optional(
    () => BuiltinCoreMode.load().timeout(const Duration(seconds: 5)),
  );
  await optional(
    () => ActressModuleGate.load().timeout(const Duration(seconds: 5)),
  );
  // TG 频道鉴权（唯一鉴权）：缓存凭证有效直接解锁免退出；无有效
  // 凭证未绑定/锁定，内置模块不装载，2 分钟倒计时已在 main 武装，
  // 断网不宽限。
  await optional(
    () => TgGroupAuth.instance.ensureStartupState().timeout(
      const Duration(seconds: 8),
    ),
  );
  // 完整性自检点（启动+鉴权后）：签名/关键文件哈希/软检测
  // 只记录降级，不挡启动不硬崩（2026-12-18 A 档）。
  unawaited(HardeningService.instance.check('startup-auth'));
  // 内置模块清单解密装载全后台（150重构）：revision 通知
  // 页面刷新，装好前页面走极小兜底表，不挡首屏。
  unawaited(() async {
    try {
      await BuiltinSiteModules.load();
    } catch (error, stack) {
      AppLog.w('startup', '内置模块后台装载失败，页面走兜底表', error: error, stack: stack);
    }
  }());

  // 可选缓存/离线箱不挡启动闸门（上游 6fcbec73a1，sync30）：
  // 先发起、不等待；首页/榜单首次读缓存前会 await pendingWarmUp，
  // 冷启动仍能拿到快照。失败仍由 optional() 吞错留日志。
  DisplayRefreshRate.install();
  unawaited(
    Future.wait<void>([
      optional(() async {
        HomeFeedCache.hiveReady = true;
        await HomeFeedCache.instance.warmUp();
      }),
      optional(() async {
        RankCache.hiveReady = true;
        await RankCache.instance.warmUp();
      }),
      // 六板块 24 小时节流闸同理（活树独有）：开箱失败只是退化为每次真加载；
      // isFresh 读点自带 _ensureBox 等在途开箱，不等启动闸门也不丢节流。
      optional(() async {
        SectionRefreshGate.hiveReady = true;
        await SectionRefreshGate.instance.warmUp();
      }),
      optional(HiveDramaDownloadStore.instance.warmUp),
      optional(HiveAudioDownloadStore.instance.warmUp),
    ]),
  );

  // 全部本地箱降级装载（150重构）：书架/历史/收藏任一箱
  // 卡住或损坏只退化该功能，不再整屏「正在读取本地数据」
  // 卡死；每箱8秒超时。
  await Future.wait<void>([
    optional(
      () => LibraryStore.instance.init().timeout(const Duration(seconds: 8)),
    ),
    optional(
      () => ShelfStore.instance.init().timeout(const Duration(seconds: 8)),
    ),
    optional(
      () => ActressFavStore.instance.init().timeout(const Duration(seconds: 8)),
    ),
    // 短剧 feed 的 点赞 也是可选本地数据，与书架同一处理：开箱失败不能让
    // 启动失败，否则一个纯装饰性的集合会拖住短剧页之外的所有功能。
    optional(() async {
      await DiggStore.instance.init();
      // DiggStore 自己把「不可用」当成「没有点赞」处理（见 _openBox）。
    }),
    // 追番关注 + 观影墓碑同样是可选本地数据：开箱失败不能拖住启动，
    // 各自把「不可用」当成「没有关注/没有墓碑」处理（见 _openBox）。
    optional(() async {
      await FollowStore.instance.init();
      await WatchStatsStore.instance.init();
    }),
    // 「上滑查看更多视频」的一次性标记同样是可选数据：读不到就当没弹过，
    // 弹一次的语义退化成「本次启动弹一次」也不能拖住启动。
    optional(() async {
      await SwipeGuideStore.instance.init();
      // SwipeGuideStore 自己把「不可用」当成「未显示」处理。
    }),
    // 官方播放页开关（PlayerBottomStyleConfig / 清屏反转 / 横屏锁）随同一份
    // 运行时配置读取；读不到就用默认值，不能拖住启动。两者的 load 内部
    // 已各自吞错，这里再包一层 optional，把「不拖启动」从约定变成结构
    // 保证（20261129 启动门加固）。
    optional(PlayerStyleConfig.load),
    // 官方播放页字号档（jk3/b 的 SP）同理：读失败回标准档，不拖启动。
    optional(ShortSeriesFontScale.load),
    // 解码器偏好必须先进内存：`NativePlayer.create` 在起播路径上直接读它，
    // 不能在那里再 await 读盘（见 DecoderPreferenceCache 的说明）。
    optional(DecoderPreferenceCache.load),
  ]);
  // 听书后台播放开关：异步读取 SharedPreferences，失败退化为默认开启。
  unawaited(AudioPreferences.instance.load());
  // 短剧「边看边往后缓存」的开关与集数：同一条装配链里读，避免播放页
  // 起来时还没加载完、拿默认值把用户关掉的开关又打开。
  unawaited(DramaCachePreferences.instance.load());
  // 详情页选集剧照开关（影视区 16:9 剧照瓦片）：读盘失败按默认开启，
  // 详情页 build 时就能拿到真值，不会先按文案格画一遍再跳版式。
  unawaited(EpisodeStillPreferences.instance.load());
  // 本地代理（FongMiTV 同款）：开关默认开，启动时读盘、开着就起服务
  // （9978 起找空闲端口），关着就不起；/proxy 的 do/siteKey 分发同
  // 时接线。失败只退化为「本次启动不常驻」，播放时按需再起，不挡启动。
  bindLocalProxyRoutes();
  // 网络容灾（GitHub 镜像回退 + DoH）：开关默认开、先读盘再装全局
  // HttpOverrides，让全应用 Dart 侧 HttpClient（含 package:http 与
  // 图片缓存管理器）在系统 DNS 失败/被污染时自动走加密 DNS 解析。
  // 覆盖不到的三条如实记账：Rust 核心解析在 Rust 侧、播放器原生
  // 取流、WebView 内核解析，都不在 Dart HttpClient 这层。
  unawaited(() async {
    try {
      await NetResiliencePreferences.instance.load();
      HttpOverrides.global = ResilientHttpOverrides();
    } catch (error, stack) {
      AppLog.w('startup', '网络容灾初始化失败，本次启动不启用', error: error, stack: stack);
    }
  }());
  unawaited(() async {
    try {
      await LocalProxyPreferences.instance.load();
      if (LocalProxyPreferences.instance.enabled.value) {
        await LocalMediaProxy.instance.start();
      }
    } catch (error, stack) {
      AppLog.w('startup', '本地代理启动失败，本次启动不常驻', error: error, stack: stack);
    }
  }());
  // 站点库：站点已随包内置（2026-11-28 取消激活令）——先静默
  // 装载打包站点库（资产内容戳判重、fail-soft 不挡启动），装
  // 载完再对账登记行；顺序串好，避免对账跑在装载前面白跑。
  // 旧的 ensureBuiltinJarSites()/ensureBuiltinImportedSites()
  // 启动调用仍保持解除（种子/jar 行由站点库行取代）。
  // 直播内置抽取与站点库装载并行起跑、不串行等：目录兜底
  // 保证直播表恒 29 源，抽取提前跑完点开即落盘清单，不与
  // 614 站导入抢同一程（2026-12-17 147 装完打开直播没有
  // 内置源定根之一：抽取被装载拖住、弹窗等满超时只剩两源）。
  unawaited(LiveSources.ensureBuiltinLoaded());
  unawaited(() async {
    // 首屏先可交互再装库（2026-12-18 群报149进软件卡死）：
    // 149换签名卸载重装=首装，站点库976站全量装载+登记对账
    // 与首帧同抢主线程，界面冻结拉丝。延后1.2秒让首屏先出、
    // 可点，再后台装；用户先点站/弹窗时读路径自己共飞同一程
    // ensureLoadedForRead，不等这个延时。
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    // 走读路径共用的就绪口：与切站弹窗/直播/管理页的补装共
    // 飞同一程（见 SiteLibraryService.ensureLoadedForRead）。
    await MidnightGate.load();
    await SiteLibraryService.instance.ensureLoadedForRead();
    await SourceRegistry.instance.syncSqlSites();
  }());
  // 内置 jar 启动时校验一次落盘：覆盖安装后指纹变了就重解，避免用户
  // 第一次点站才解包、还撞上并发（见 jar_bridge 的竞态修复说明）。
  // 尽力而为，不挡启动；已落盘且指纹对得上时只是两次 MD5 读盘。
  // jar校验延后错峰（2026-12-18卡死定根）：zakatv.jar 8.4MB
  // 解密+MD5与装库同抢首帧。首屏可交互后6秒再验、两jar错开，
  // 用户先点jar站时取流链自己按需装，不等校验。
  unawaited(() async {
    await Future<void>.delayed(const Duration(seconds: 6));
    await JarBridge.verifyBuiltinJar(
      assetPath: zakatvJarAsset,
      configId: zakatvJarId,
      md5: zakatvJarMd5,
    );
    await JarBridge.verifyBuiltinJar(
      assetPath: youtubeJarAsset,
      configId: youtubeJarId,
      md5: youtubeJarMd5,
    );
    // 唱KTV 合并内置 pan jar：同路校验落盘，点 KTV 站
    // 不等解包（资产未到静默，点站时取流链再按需装）。
    await JarBridge.verifyBuiltinJar(
      assetPath: panJarAsset,
      configId: panJarId,
      md5: panJarMd5,
    );
  }());
  // （内置导入站的 ensureBuiltinImportedSites 启动调用同样已解除，
  // 见上方站点库对账说明。）
  // 插件系统接线（用户 2026-11-26 令）：试加载走 QuickJS 运行时
  // 探针；装/卸/启停后登记表对账；站 key 撞名判定查登记表 + 站表。
  // 接线只是赋值与单例构造，正常不会失败；仍包一层护栏：插件
  // 系统坏掉只能让插件功能不可用，不许拖住启动（20261129 加固）。
  try {
    IdjPluginStore.probeHandler = IdjRuntime(
      store: SourceRegistry.instance.idjStore,
    ).probe;
    IdjPluginStore.onInstalledChanged = () {
      unawaited(SourceRegistry.instance.syncIdjPluginSites());
    };
    HopePluginStore.onInstalledChanged = () {
      unawaited(SourceRegistry.instance.syncHopePluginSites());
    };
    IdjPluginStore.siteKeyTaken = (siteKey) {
      if (SourceRegistry.instance.customById(siteKey) != null) return true;
      return allDramaSites.any((site) => site.id == siteKey);
    };
  } catch (error, stack) {
    AppLog.w('startup', '插件系统接线失败，插件功能本会话不可用', error: error, stack: stack);
  }
  // 短剧切后台悬浮窗开关（#24）：异步读取，失败退化为默认关闭。
  unawaited(PlayerPreferences.loadFloatingWindow());
  // 系统画中画「按 Home 自动进窗」开关：异步读取，失败退化为默认关闭。
  unawaited(PlayerPreferences.loadPipAutoEnter());
  // 播放器内核选择（多内核批）：异步读取，失败退化为默认 EXO。
  unawaited(PlayerPreferences.loadKernel());
  // EXO 渲染方式（表面/纹理）：异步读取，失败退化为默认表面。
  unawaited(PlayerPreferences.loadRenderMode());
  // 离线缓存的网络门（官方 onNetChangeCheck）：断网/只剩计费链路时
  // 自动暂停下载队列，半成品保留。监听失败只退化为「无自动暂停」。
  try {
    Connectivity().onConnectivityChanged.listen((results) {
      final view = foldConnectivity(results);
      DramaDownloader.instance.updateConnectivity(
        online: view.online,
        metered: view.metered,
      );
      AudioDownloader.instance.updateConnectivity(
        online: view.online,
        metered: view.metered,
      );
      // 网络变化时重新应用出口代理：用户开关 VPN/梯子后，系统代理变了，
      // 核心的出口要跟着变（有代理走代理、无代理传空串回直连）；失败不抛、
      // 不影响下载队列的门控。
      unawaited(SystemProxyService.applyEgressProxy());
    });
  } catch (_) {
    // 监听连通性只为自动暂停下载；拿不到不构成启动失败，但值得留一条记录，
    // 否则「断网没自动暂停」会被当成下载器自己的 bug。
    AppLog.w('startup', '连通性监听注册失败，自动暂停下载不可用');
  }
  // 海报缓存的字节预算清扫：超额时删最旧的图。失败不影响任何页面。
  // 延后10秒错峰首帧（2026-12-18卡死定根：目录扫描不抢启动）。
  unawaited(() async {
    await Future<void>.delayed(const Duration(seconds: 10));
    await PosterCache.instance.enforceBudget();
  }());
  // 小米澎湃 OS 公平运行内存：注册 TRIM/KILL 通道回调。必须在启动时构造，
  // 否则广播到达时 Dart 侧还没有处理函数，原生侧只能按“未处理”回。
  // 注册失败只退化为「无公平内存回调」，不许拖住启动（20261129 加固）。
  try {
    FairMemoryService.instance.init();
  } catch (error, stack) {
    AppLog.w('startup', '公平内存回调注册失败，已跳过', error: error, stack: stack);
  }
  // 偏好整体读不到（平台存储异常）时全部偏好退化为默认值继续
  // 启动：偏好与本地数据是两回事，不许互相挡门（20261129 加固）。
  final sp = await _loadPreferencesOrNull().timeout(
    const Duration(seconds: 5),
    onTimeout: () => null,
  );
  if (sp != null) {
    // Note: Optional preference schemas cannot block local data startup; see
    // .agents/notes/implemented/bug-fix/2026-09-17-persistent-data-and-web-cancellation.md.
    final savedTheme = sp.get(themeModeKey);
    themeModeNotifier.value = themeModeFromName(
      savedTheme is String ? savedTheme : null,
    );
    // 墨水屏模式与深色模式同为可选偏好：读不到退化为关闭，不拖住启动。
    einkModeNotifier.value = sp.getBool(einkModeKey) ?? false;
    // OLED 纯黑与墨水屏互斥；两个旧值同时为 true 时墨水屏优先。
    oledModeNotifier.value = sp.getBool(oledModeKey) ?? false;
    // 背景主题：读不到或非法值退化为默认，不拖住启动。
    backgroundNotifier.value = AppBackground.decode(
      sp.getString(backgroundKey),
      sp.getString(backgroundImageKey),
    );
    backgroundAnimationNotifier.value =
        sp.getBool(backgroundAnimationKey) ?? true;
    // 皮肤（整套界面风格）：读不到或非法值退化为仙侠，不拖住启动。
    skinNotifier.value = appSkinFromName(sp.getString(appSkinKey));
    // 播放页布局（短剧上下分屏/左右分栏）同样是可选偏好：读不到退化为
    // 沉浸式，不阻塞启动。
    PlayerLayoutPreferences.mode.value = PlayerLayoutPreferences.decode(
      sp.getString(PlayerLayoutPreferences.key),
    );
    // 短剧分区上次停在哪个频道（官方 SP `last_tab_type`）：同样只读一次，
    // 页面在 initState 同步取用，首帧不会先闪「推荐」。
    DramaChannelPreferences.load(sp);
    // 页面净化总开关（12.79 批5）：读不到退化为默认开，不拖住启动。
    PagePurifyPreferences.applyStored(sp.getBool(pagePurifyEnabledKey));
  }
}

/// 读 SharedPreferences 实例；平台存储异常时回 null（调用方按
/// 「全部偏好用默认值」降级），不让偏好层把启动门挡死。
Future<SharedPreferences?> _loadPreferencesOrNull() async {
  try {
    return await SharedPreferences.getInstance();
  } catch (error, stack) {
    AppLog.w('startup', '偏好读取失败，本次启动使用默认值', error: error, stack: stack);
    return null;
  }
}

class FqApp extends StatefulWidget {
  const FqApp({super.key});

  @override
  State<FqApp> createState() => _FqAppState();
}

class _FqAppState extends State<FqApp> {
  // Official tabbar + 18dp applies on every page. Our floating dock is 64
  // high with an 8px gap; the desktop shell has no bottom bar.
  final _audioRoutes = AudioFloatingRoutes(
    defaultBottomInset: isWindowsDesktop ? 0 : 72,
  );
  final _musicRoutes = MusicInlineRouteObserver();
  // 底部导航栏 inset 稳定地板（上游 635fa93）：沉浸页藏系统栏时
  // 非沉浸路由底栏不跳高。原生件须随整包，热补丁带不了时回落
  // MediaQuery 几何缓存。
  final _systemInsets = SystemBottomInsetController();
  // Desktop fullscreen reparents the content; keep the playback owner alive.
  final _audioScopeKey = GlobalKey();
  final _navigatorKey = isWindowsDesktop
      ? DesktopPlatform.navigatorKey
      : GlobalKey<NavigatorState>();

  @override
  void initState() {
    super.initState();
    // 外部打开导入（导入核查第二卷）：首帧后绑定 intake 呈现
    // 协调——用户在电报/文件管理器里点开站源文件选本 App 时，
    // 原生层送来的文件在这里排队分流导入并给中文结果。桌面版
    // 没有原生接收侧，绑定后两路来源都自然静默。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      ExternalIntakePresenter.instance.bind(_navigatorKey);
      // 挂载库后台补线「补好提醒」：同点位绑定（2 秒浮层、
      // 只报喜、合并、只提醒一次，见呈现器文件头）。
      MountedRefillNoticePresenter.instance.bind(_navigatorKey);
      // 一键检测报告从根导航出：用户中途关掉站点库弹窗也弹得到
      // （2026-12-08 用户令）。
      SiteDetectReportPresenter.instance.bind(_navigatorKey);
      // 热更新（2026-12-15 用户令从仓库热更新）：启动确认补丁
      // 启动成功并查仓库补丁、下载完从根导航弹重启确认。
      HotUpdatePresenter.instance.bind(_navigatorKey);
      // 内置站点热更新（2026-12-16 用户令）：启动/回前台/
      // 定时自动查内置站点清单，装完当场生效不用重启。
      BuiltinSiteUpdatePresenter.instance.bind(_navigatorKey);
      // 海阔口令剪贴板全局监听（二期）：回前台＋冷启首帧各查
      // 一次，任意页面都能弹导入确认（三护栏在检测函数里）。
      HaikuoClipboardMonitor.instance.install(
        contextProvider: () => _navigatorKey.currentContext,
      );
    });
  }

  @override
  void dispose() {
    BackendService.instance.cancelStartupTimeout();
    _audioRoutes.dispose();
    _systemInsets.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 网页引擎取页绑定导航键：伍果走 WebView 过指纹门，取页时往导航
    // 的 Overlay 里插离屏页；绑定是幂等赋值，每次重建都可跑。
    WebViewPageFetcher.bind(_navigatorKey);
    MaccmsContentClient.defaultWebFetch = WebViewPageFetcher.fetch;
    return ValueListenableBuilder<ThemeMode>(
      valueListenable: themeModeNotifier,
      builder: (context, mode, _) {
        return ValueListenableBuilder<bool>(
          valueListenable: einkModeNotifier,
          builder: (context, eink, _) {
            return ListenableBuilder(
              listenable: Listenable.merge([
                oledModeNotifier,
                backgroundNotifier,
                skinNotifier,
              ]),
              builder: (context, _) {
                final oled = oledModeNotifier.value;
                final background = backgroundNotifier.value;
                final skin = skinNotifier.value;
                // 墨水屏强制浅色纯黑白：深色反白在墨水屏上残影最重。
                final effectiveMode = eink ? ThemeMode.light : mode;
                return MaterialApp(
                  navigatorKey: _navigatorKey,
                  navigatorObservers: [_audioRoutes, _musicRoutes],
                  builder: (context, child) {
                    final playback = AudioPlaybackScope(
                      key: _audioScopeKey,
                      navigatorKey: _navigatorKey,
                      recentListen: loadRecentListen,
                      child: child ?? const SizedBox.shrink(),
                    );
                    // mui 本地化补在 Navigator 之上：外壳是 SDK MaterialApp，
                    // 只提供 SDK 型的 MaterialLocalizations；material_ui 的
                    // showModalBottomSheet/showDialog 在调用点与路由里都要 mui
                    // 自己的那份（见 reader_material_localizations.dart）。
                    // Localizations.override 是叠加式合并，SDK 的 delegates
                    // 仍在，不动 localizationsDelegates 那行（#79 钉住它）。
                    // 音乐迷你播放器全局宿主（2026-12-23 20:07
                    // 令）：模块视图保活+迷你条在任何界面都在，
                    // 退出模块收起不停播。
                    final framed = MusicMiniPlayerHost(
                      navigatorKey: _navigatorKey,
                      child: StableSystemInsetsScope(
                        controller: _systemInsets,
                        child: ReaderMaterialLocalizations(
                          child: AudioFloatingRouteScope(
                            routes: _audioRoutes,
                            child: isWindowsDesktop
                                ? DesktopAppFrame(child: playback)
                                : playback,
                          ),
                        ),
                      ),
                    );
                    // 图片背景：图片铺满 + 半透明罩（浅色罩白、深色罩黑），
                    // 正文颜色按主题亮度来，罩住后仍可读；墨水屏不铺图。
                    if (!eink &&
                        background.isImage &&
                        background.imagePath != null) {
                      final isDark =
                          Theme.of(context).brightness == Brightness.dark;
                      final scrim = isDark ? Colors.black : Colors.white;
                      return MinimizedWindowsHost(
                        child: ImportProgressMiniBarHost(
                          navigatorKey: _navigatorKey,
                          child: Stack(
                            children: [
                              Positioned.fill(
                                child: Image.file(
                                  File(background.imagePath!),
                                  fit: BoxFit.cover,
                                  errorBuilder: (context, _, _) =>
                                      Container(color: scrim),
                                ),
                              ),
                              Positioned.fill(
                                child: Container(
                                  color: scrim.withValues(alpha: 0.55),
                                ),
                              ),
                              framed,
                            ],
                          ),
                        ),
                      );
                    }
                    return MinimizedWindowsHost(
                      child: ImportProgressMiniBarHost(
                        navigatorKey: _navigatorKey,
                        child: framed,
                      ),
                    );
                  },
                  title: kAppDisplayName,
                  debugShowCheckedModeBanner: false,
                  // OLED 纯黑只在深色下生效（浅色时 createTheme 直接忽略）。
                  theme: _theme(
                    Brightness.light,
                    eink: eink,
                    oled: oled,
                    background: background,
                    skin: skin,
                  ),
                  darkTheme: _theme(
                    Brightness.dark,
                    eink: eink,
                    oled: oled,
                    background: background,
                    skin: skin,
                  ),
                  themeMode: effectiveMode,
                  // 全 App 文案是中文，系统文本菜单（复制/粘贴/全选）与 Material
                  // 内置文案也必须跟着中文：缺 delegates 时一律回退英文（#79）。
                  locale: const Locale('zh', 'CN'),
                  supportedLocales: const [Locale('zh', 'CN'), Locale('en')],
                  localizationsDelegates: GlobalMaterialLocalizations.delegates,
                  // TG 鉴权首启门（用户令「安装后第一弹窗输入 ID」）：
                  // 未验证通过时全屏验证页（找机器人要注册 ID 说明+
                  // 输入框+2 分钟倒计时）盖住主界面，验证通过才进；
                  // 已绑定且凭证有效启动直进。运行时凭证失效同样
                  // 回到验证页。主界面保持挂载在下层，解锁不重初始化。
                  home: ValueListenableBuilder<TgAuthState>(
                    valueListenable: TgGroupAuth.instance.state,
                    builder: (context, tgState, _) {
                      final tgLocked =
                          TgGroupAuth.instance.enforced &&
                          (tgState == TgAuthState.unbound ||
                              tgState == TgAuthState.locked);
                      return Stack(
                        children: [
                          AppBootstrap(
                            backendStarter: BackendService.instance.start,
                            child: const RootShell(),
                          ),
                          if (tgLocked)
                            const Positioned.fill(child: TgGroupAuthPage())
                          else
                            // 今日签到门（用户令）：已绑定但今天没
                            // 签到盖签到提示页去群里签到，签完轮询
                            // 自动撤页进界面；已签到当天不提示。
                            ValueListenableBuilder<bool>(
                              valueListenable: TgGroupAuth.instance.checkinGate,
                              builder: (context, gate, _) =>
                                  gate && TgGroupAuth.instance.enforced
                                  ? const Positioned.fill(
                                      child: TgCheckinGatePage(),
                                    )
                                  : const SizedBox.shrink(),
                            ),
                        ],
                      );
                    },
                  ),
                );
              },
            );
          },
        );
      },
    );
  }

  ThemeData _theme(
    Brightness brightness, {
    bool eink = false,
    bool oled = false,
    AppBackground? background,
    AppSkin skin = AppSkin.xianxia,
  }) => AppTheme.createTheme(
    brightness,
    einkMode: eink,
    oledMode: oled,
    background: background,
    skin: skin,
  );
}

/// 本地数据后台装载（2026-12-22 用户令：启动读取本地数据
/// 不要出现、直接进软件界面后台一直挂着）：主界面首帧即
/// 挂载，本地箱在后台开；各页对未就绪箱有防护（空态/
/// 就绪信号刷新），装载真失败只顶横幅重试，不整屏拦。
/// Failed initialization is retryable without clearing or
/// replacing the user's data.
///
/// When [backendStarter] is provided, the backend starts concurrently with
/// local-data init instead of waiting for it (the two chains are independent:
/// the backend only needs the asset bundle + app dir, never Hive/SharedPrefs
/// stores). The backend future is deliberately NOT awaited here: RootShell
/// awaits the same shared future (BackendService.start is idempotent) and
/// owns backend-error UI. When null (widget tests), no backend starts here.
class AppBootstrap extends StatefulWidget {
  final Widget child;
  final Future<void> Function()? initializer;
  final Future<void> Function()? backendStarter;

  const AppBootstrap({
    super.key,
    required this.child,
    this.initializer,
    this.backendStarter,
  });

  @override
  State<AppBootstrap> createState() => _AppBootstrapState();
}

class _AppBootstrapState extends State<AppBootstrap> {
  bool _initializing = false;
  bool _failed = false;
  Future<void>? _backendFuture;

  @override
  void initState() {
    super.initState();
    _initialize();
  }

  Future<void> _initialize() async {
    if (_initializing) return;
    _initializing = true;
    if (mounted && _failed) setState(() => _failed = false);
    // 本地服务与本地数据并行后台起（两链独立）；重试不重起。
    _backendFuture ??= widget.backendStarter?.call();
    // 后端失败由 RootShell 横幅呈现，这里只防未处理异步错误。
    unawaited(_backendFuture?.then<void>((_) {}, onError: (_) {}));
    try {
      // 默认路先等启动装配（鉴权门解锁出 boot 配置）再开
      // 本地箱，承重口径不变；等待全在后台，界面已先出。
      await (widget.initializer ??
          () async {
            await _bootOnce();
            await _initializeLocalData();
          })();
      startupLocalDataReady.value = true;
      if (mounted && _failed) setState(() => _failed = false);
    } catch (_) {
      // 不写日志（同旧口径：持久化未开时日志 I/O 会排队
      // 挂住失败路径）；失败由横幅重试与 runZonedGuarded 呈现。
      if (mounted) setState(() => _failed = true);
    } finally {
      _initializing = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    // 界面先行：装载中不整屏转圈，主界面直接可用；真失败
    // 只在顶部压一条横幅给重试，界面照常在下面。
    if (!_failed) return widget.child;
    return Column(
      children: [
        Material(
          color: Theme.of(context).colorScheme.errorContainer,
          child: SafeArea(
            bottom: false,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              child: Row(
                children: [
                  const Icon(LucideIcons.triangle_alert, size: 18),
                  const SizedBox(width: 8),
                  const Expanded(child: Text('无法读取本地数据，本地数据暂时无法打开')),
                  TextButton(onPressed: _initialize, child: const Text('重试')),
                ],
              ),
            ),
          ),
        ),
        Expanded(child: widget.child),
      ],
    );
  }
}

class RootShell extends StatefulWidget {
  final Future<void> Function()? backendStarter;

  const RootShell({super.key, this.backendStarter});

  @override
  State<RootShell> createState() => _RootShellState();
}

class _RootShellState extends State<RootShell>
    with SingleTickerProviderStateMixin {
  int _index = 0;

  /// 页签 id ↔ 页索引映射：下标即 LazyIndexedStack 的页索引，
  /// 顺序与 kBottomNavDefaultOrder 一致。页索引语义不变，底栏的
  /// 排序/隐藏只在这层映射之上做。
  static const List<String> _pageTabIds = kBottomNavDefaultOrder;

  /// 底栏页签偏好（顺序 + 隐藏集），变化时重建底栏。
  final BottomNavPrefs _bottomNavPrefs = BottomNavPrefs.instance;

  /// 底栏编辑态（长按页签进入）：拖动排序、点角标隐藏。
  bool _editingNav = false;

  /// 已装 DS 模块的底栏钮（2026-12-23 用户令：三个模块
  /// 安装了在导航栏新增、短剧进短剧区/多媒体组、阅听进
  /// 阅读组）：装/卸即时增减，没装不占位。
  Map<String, List<BottomNavModuleTab>> _moduleTabs = const {};
  Map<String, String> _moduleTitles = const {};

  /// 已装 vpm 模块版本（底栏长按卸载确认弹窗显名+版本）。
  Map<String, String> _vpmModuleVersions = const {};

  /// 模块页签表加载代次（2026-12-24 用户令安装也要和
  /// 页签一起显示、卸载连页签一起卸载）：装/卸连发多次
  /// _loadDsModules 并发跑，旧一趟读的是装前/卸前清单、
  /// 图标循环又慢，后完成会把新页签表盖回旧表——装了
  /// 导航里没有、卸了页签还在。只认最后一趟的结果。
  int _moduleTabsLoadGen = 0;

  /// 已装 vpm 音乐模块 id 集：点模块钮按 id 分流 DS 页/
  /// VPM 页（MusicBox 进多媒体组，2026-12-23 用户令）。
  Set<String> _vpmModuleIds = const {};

  /// 已装 DS 服务模块 id 集（弹幕/阅读源/网盘驱动等）：
  /// 装了进对应分组底栏，点开走服务页拉起，不再只在
  /// 市场卡片里够得着（2026-12-24 用户令模块要对应）。
  Set<String> _dsServerModuleIds = const {};
  bool _backendReady = false;

  /// 3D 翻转切换的控制器（游戏已摘，当前恒为 0，翻转动画不再触发）。
  late final AnimationController _flipController = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 600),
  );

  /// 底部导航「演员库」tab（门禁已删，空壳版去游戏，2026-12-10：
  /// 演员库常开；内置版去游戏，2026-12-11：同口径）。
  Widget _actressLibraryTab() {
    if (!ActressModuleGate.available) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(32),
          child: Text('演员库未安装\n到插件市场安装「演员库」插件后显示', textAlign: TextAlign.center),
        ),
      );
    }
    if (!MidnightGate.activated.value) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(32),
          child: Text('18 成人内容未开启\n到设置里打开后显示演员库', textAlign: TextAlign.center),
        ),
      );
    }
    // 入口口径（2026-11-30 整搬批定版）：演员库整模块以火蚁
    // 版搬入，入口改指火蚁版主页 ActressNvkuPage（首页作品
    // 流/女优名单/游戏收藏三页签）；凡人旧原生页
    // （actress_library_native_page）与合并网页入口/桥/资源
    // 随整搬退役删除（裁决见整搬报告）。
    return ActressNvkuPage(
      repository: XiuxianAppRepository.shared,
      store: LocalStore.instance,
    );
  }

  /// 首页 feed 的滚动控制器，由壳层持有以便底部栏触发回顶部。

  /// 首页 feed 的滚动控制器，由壳层持有以便底部栏触发回顶部。
  final ScrollController _homeScroll = ScrollController();

  /// 上一次「重复点击底部首页 tab」的时间，用于 800ms 防抖。
  ///
  /// 官方对重复点击用 `throttleFirst(800L, MILLISECONDS)`
  /// （BookshelfVideoMultiTabFragment.java:101）。
  DateTime? _lastHomeTabRepeatAt;

  /// 底部 tab 被选中。重复点当前 tab 时回到首页顶部。
  ///
  /// 官方把它放在底部栏而不是页内：`onBottomTabRepeatClick()` 转发到当前
  /// fragment，最终是 `scrollToPosition(0)`（BookshelfVideoTabFragment.java:247）。
  /// 首页头部是普通 sliver（不是折叠 AppBar），把 offset 归零即等价，吸顶的
  /// 分类栏会自己重新吸住。
  void _selectTab(int index) {
    if (index != _index) {
      // 底栏切回影视/点播等非首页区：核心模块区内嵌先
      // 收起成迷你条保活不停播，模块视图永驻宿主只移出
      // 屏幕外，不卸载不 destroy（用户 2026-12-23
      // 21:56 报 MusicK 返回影视这边就停止播放）。
      if (_pageTabIds[index] != 'home') {
        MusicMiniPlayerController.instance.leaveInline();
      }
      setState(() => _index = index);
      return;
    }
    if (index != 0) return; // 只有首页有 feed 需要回顶
    final now = DateTime.now();
    final last = _lastHomeTabRepeatAt;
    if (last != null && now.difference(last).inMilliseconds < 800) return;
    _lastHomeTabRepeatAt = now;
    if (!_homeScroll.hasClients) return;
    // 官方是瞬间跳转（scrollToPosition(0)），没有动画。
    _homeScroll.jumpTo(_homeScroll.position.minScrollExtent);
  }

  String? _backendError;

  @override
  void initState() {
    super.initState();
    // 短剧频道在推荐（视频流）与浅色页之间切换时，悬浮 dock 和系统导航栏
    // 要跟着换肤，所以停在壳层的 build 里监听。
    dramaLightPageNotifier.addListener(_onDramaChromeChanged);
    _bottomNavPrefs.addListener(_onBottomNavChanged);
    MidnightGate.activated.addListener(_onAdultToggleChanged);
    // 本地数据后台装载就绪后整壳重画一遍：降级横幅判定、
    // 各页本地段（书架/历史/收藏）按真箱刷新。
    startupLocalDataReady.addListener(_onLocalDataReady);
    DsBinaryPluginStore.instance.installedRevision.addListener(
      _onDsModulesChanged,
    );
    DsServerPluginStore.instance.installedRevision.addListener(
      _onDsModulesChanged,
    );
    VpmModuleStore.instance.installedRevision.addListener(_onDsModulesChanged);
    // 所有 vpm 模块不跳转页面（用户 2026-12-23 21:15 令）：
    // 内嵌打开请求先切回首页，首页再选中顶部核心模块区。
    _lastInlineTabRequest = MusicMiniPlayerController.instance.inlineTabRequest;
    MusicMiniPlayerController.instance.addListener(_onInlineTabRequest);
    unawaited(_bottomNavPrefs.load());
    unawaited(_loadDsModules());
    _startBackend();
  }

  void _onDsModulesChanged() {
    // 卸载连页签一起卸载（用户 2026-12-24 00:32 令）：
    // 卸载事件一到先当场摘掉该模块的底栏页签/钮，再异步
    // 重扫已装表对账，不等重扫完成才消失、更不被旧一趟
    // 加载盖回复活（代次守卫见 _loadDsModules）。
    _removeUninstalledModuleTab(
      DsBinaryPluginStore.instance.lastInstalledChange.value,
      DsBinaryPluginStore.instance.installedRevision.value,
    );
    _removeUninstalledModuleTab(
      VpmModuleStore.instance.lastInstalledChange.value,
      VpmModuleStore.instance.installedRevision.value,
    );
    unawaited(_loadDsModules());
  }

  void _removeUninstalledModuleTab(
    ({int revision, String moduleId, bool installed})? change,
    int revision,
  ) {
    if (change == null || change.installed || change.revision != revision) {
      return;
    }
    final id = change.moduleId;
    final hasTab = _moduleTabs.values.any(
      (tabs) => tabs.any((tab) => tab.id == id),
    );
    if (!hasTab &&
        !_moduleTitles.containsKey(id) &&
        !_vpmModuleIds.contains(id)) {
      return;
    }
    if (!mounted) return;
    setState(() {
      _moduleTabs = {
        for (final entry in _moduleTabs.entries)
          entry.key: [
            for (final tab in entry.value)
              if (tab.id != id) tab,
          ],
      };
      _moduleTitles = {..._moduleTitles}..remove(id);
      _vpmModuleIds = {..._vpmModuleIds}..remove(id);
      _vpmModuleVersions = {..._vpmModuleVersions}..remove(id);
    });
  }

  int _lastInlineTabRequest = 0;

  void _onInlineTabRequest() {
    final request = MusicMiniPlayerController.instance.inlineTabRequest;
    if (request == _lastInlineTabRequest) return;
    _lastInlineTabRequest = request;
    if (!mounted) return;
    final homeIndex = _pageTabIds.indexOf('home');
    if (homeIndex >= 0 && _index != homeIndex) {
      setState(() => _index = homeIndex);
    }
  }

  Future<void> _loadDsModules() async {
    final gen = ++_moduleTabsLoadGen;
    try {
      final dsInstalled = await DsBinaryPluginStore.instance.installed();
      final serverInstalled = await DsServerPluginStore.instance.installed();
      // 唱KTV 合并内置：启动先自动装内置模块（缺失/旧版才
      // 装，装好触发在线曲库预载），底栏钮同场出现，不用
      // 去市场装。资产未到静默，不挡界面。
      await VpmModuleStore.instance.ensureBuiltinKtvModule();
      // dr引擎已装旧版自动更新到 v1.7.15（2026-12-30
      // 用户上传令引擎更新），未装不强装；更新完下面
      // installed() 读到的即新版，autoLoad 加载新引擎。
      await VpmModuleStore.instance.ensureDrEngineUpdate();
      final vpmInstalled = await VpmModuleStore.instance.installed();
      // autoStart 服务启动拉起（danmu/epg/iptv/pan 等后台
      // 服务重启 app 即停的定根）：不阻塞界面，运行时缺失
      // 自动补装。
      unawaited(
        DsServerPluginStore.instance.startAutoStartServices(
          ensureRuntime: PluginMarketStore.instance.ensureDsRuntime,
        ),
      );
      // vpm 引擎模块启动即加载登记站源（registerSource
      // 真进站源列表，不等打开模块页）。
      ensureVpmHostHandler();
      // 演员库插件给 Koreplay 用（2026-12-31 用户澄清），
      // 鸿蒙视界不自动安装、不露底栏/模块区/市场入口；
      // 壳内原生演员库页签保留。宿主桥登记保留无害。
      ActressPluginHost.ensureRegistered();
      for (final info in vpmInstalled.values) {
        if (isActressPluginModuleId(info.id)) continue;
        if (info.autoLoad) {
          unawaited(vpmLoadModule(info));
        }
      }
      // 音乐数据库内置自动加载：唱KTV 已装则启动即后台预载
      // 曲库（装/卸变更走同一路），打开模块直接出歌。
      if (vpmInstalled.containsKey(kKtvModuleId)) {
        unawaited(VpmModuleStore.instance.preloadKtvMusicDb());
      }
      // 模块自带图标（底栏模块钮美化）：有真图标用真图标，
      // 没有的底栏回落彩色立体通用图标。
      final iconPaths = <String, String>{};
      // 图标逐个容错：单个模块图标读失败只回落通用图标，
      // 不许整趟加载作废、刚装好的模块页签跟着不显示。
      for (final info in dsInstalled.values) {
        try {
          final path = await DsBinaryPluginStore.instance.iconPathOf(info.id);
          if (path.isNotEmpty) iconPaths[info.id] = path;
        } catch (_) {}
      }
      for (final info in vpmInstalled.values) {
        try {
          final path = await VpmModuleStore.instance.iconPathOf(info);
          if (path.isNotEmpty) iconPaths[info.id] = path;
        } catch (_) {}
      }
      // 只认最后一趟：装/卸后新一趟已启动，旧趟结果作废，
      // 安装后页签显示、卸载后页签消失都以最新清单为准。
      if (!mounted || gen != _moduleTabsLoadGen) return;
      setState(() {
        _moduleTabs = bottomNavModuleTabs([
          for (final info in dsInstalled.values)
            (id: info.id, title: info.title),
          for (final info in serverInstalled.values)
            // 成人服务（hentai-node）未开门控不摆底栏钮。
            if (!info.adult || MidnightGate.activated.value)
              (id: info.id, title: info.name),
          for (final info in vpmInstalled.values)
            // 演员库插件给 Koreplay 用，底栏不摆入口（已装
            // 存量也隐藏）；成人门过滤照旧，原生演员库页签不动。
            if (!isActressPluginModuleId(info.id) &&
                (!info.isAdultModule || MidnightGate.activated.value))
              (id: info.id, title: info.name),
        ], iconPaths: iconPaths);
        _moduleTitles = {
          for (final info in dsInstalled.values) info.id: info.title,
          for (final info in serverInstalled.values) info.id: info.name,
          for (final info in vpmInstalled.values)
            if (!isActressPluginModuleId(info.id)) info.id: info.name,
        };
        _vpmModuleIds = {
          for (final id in vpmInstalled.keys)
            if (!isActressPluginModuleId(id)) id,
        };
        _vpmModuleVersions = {
          for (final info in vpmInstalled.values)
            if (!isActressPluginModuleId(info.id)) info.id: info.version,
        };
        _dsServerModuleIds = serverInstalled.keys.toSet();
      });
    } catch (_) {
      // 模块目录读不出不挡主界面，底栏只是不摆模块钮。
    }
  }

  void _openDsModule(String pluginId) {
    final title = _moduleTitles[pluginId] ?? pluginId;
    // 所有 vpm 模块不跳转页面（用户 2026-12-23 21:15 令）：
    // 底栏模块钮点开切到首页顶部核心模块区内嵌展开；DS 二进制
    // 插件照旧推页（不在本令范围）。
    if (_vpmModuleIds.contains(pluginId)) {
      MusicMiniPlayerController.instance.requestInlineTab(pluginId, title);
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => DsPluginPage(
          pluginId: pluginId,
          title: title,
          isServer: _dsServerModuleIds.contains(pluginId),
        ),
      ),
    );
  }

  /// 底栏 vpm 插件长按卸载（2026-12-31 用户令「底部导航
  /// vpm插件支持长按卸载」）：只认已装 vpm 模块，DS/服务
  /// 模块与内置原生页签长按不卸载。弹确认显插件名+版本，
  /// 确认后先停该模块播放保活（保活视图/迷你条/壳音频），
  /// 再走 VpmModuleStore.uninstall 真删落盘；installedRevision
  /// 触发底栏摘钮与核心模块区刷新，装卸即时生效不重启。
  Future<void> _confirmUninstallVpmModule(String pluginId) async {
    if (!_vpmModuleIds.contains(pluginId)) return;
    final name = _moduleTitles[pluginId] ?? pluginId;
    final version = _vpmModuleVersions[pluginId] ?? '';
    // 演员库插件卸载默认保留数据（批1）：选项弹窗写明
    // 保留约148MB库，另给删缓存/删全部（自导入二次确认）。
    if (pluginId == kActressModuleId) {
      final option = await showActressUninstallDialog(
        context,
        name: name,
        version: version,
        selfImportedDb: await actressDbIsSelfImported(),
      );
      if (option == null || !mounted) return;
      try {
        final controller = MusicMiniPlayerController.instance;
        if (controller.moduleId == pluginId) {
          await controller.closeModule();
          await controller.stopShellMedia();
        }
        await VpmModuleStore.instance.uninstall(pluginId);
        await applyActressUninstallDataOption(option);
        if (!mounted) return;
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('已卸载「$name」')));
      } catch (e) {
        if (!mounted) return;
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('卸载失败：$e')));
      }
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('卸载插件？'),
        content: Text(version.isEmpty ? '卸载「$name」？' : '卸载「$name」v$version？'),
        actions: [
          TextButton(
            key: const Key('bottom_nav_uninstall_cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            key: const Key('bottom_nav_uninstall_confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('卸载'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      final controller = MusicMiniPlayerController.instance;
      if (controller.moduleId == pluginId) {
        await controller.closeModule();
        await controller.stopShellMedia();
      }
      await VpmModuleStore.instance.uninstall(pluginId);
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('已卸载「$name」')));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('卸载失败：$e')));
    }
  }

  void _onLocalDataReady() {
    if (mounted) setState(() {});
  }

  void _onDramaChromeChanged() {
    if (mounted) setState(() {});
  }

  void _onBottomNavChanged() {
    if (mounted) setState(() {});
  }

  /// 18 开关切换即时生效：关时若停在演员库页回首页，底栏入口随之显隐。
  void _onAdultToggleChanged() {
    if (!mounted) return;
    if (!MidnightGate.activated.value && _pageTabIds[_index] == 'actress') {
      _index = 0;
    }
    // 开 18 演员库必显：清覆盖装残留的隐藏集（测试版界面默认
    // 隐藏演员库是用户定版底栏，正式版同口径不自动恢复）。
    if (!kHmysUi && MidnightGate.activated.value) {
      unawaited(_bottomNavPrefs.restore('actress'));
    }
    // 成人门切换即时重扫模块页签（底栏成人模块钮显隐）。
    unawaited(_loadDsModules());
    setState(() {});
  }

  /// 编辑态点角标隐藏页签：被守卫拦下（只剩最后一个可见页签）
  /// 时给中文提示。
  Future<void> _onHideNavTab(String id) async {
    final ok = await _bottomNavPrefs.hide(id);
    if (!ok && mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('至少保留一个页签')));
    }
  }

  /// A backend (re)start already in flight. Retries tapped twice must not
  /// start the core twice; the guard also keeps a retry from flashing the
  /// loading screen — while it runs, the old error stays on the degraded
  /// banner and the main UI stays up (see [_degradedShell]).
  bool _backendStarting = false;

  Future<void> _startBackend() async {
    if (_backendStarting) return;
    _backendStarting = true;
    try {
      await (widget.backendStarter ?? BackendService.instance.start)();
      startupBackendReady.value = true;
      if (mounted) {
        setState(() {
          _backendReady = true;
          _backendError = null;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _backendError = '$e';
        });
      }
    } finally {
      _backendStarting = false;
    }
  }

  /// 底栏页签 id → 页。实验版分区页（小说/影视/漫画/听书/首页）
  /// 各开锁区首页：顶部只显本区站点分类；短剧/网盘等各显自己
  /// 分类（2026-12-14 用户定版，各底部页签独立顶部分类）。
  Widget _pageForTab(String id) {
    // 返回选择页签（实验版）：各区顶部/页内入口点开选择面板，
    // 选中即切底栏页签；可选序列与底栏可见序列同口径。
    // 分组底栏后可选序列 = 两组子页签全集 + 首页/我的。
    // 选择页签按成人门过滤（批1）：门关时不列演员库。
    final tabPickerIds = kHmysUi
        ? [
            for (final id in kHmysTabPickerIds)
              if (id != 'actress' || MidnightGate.activated.value) id,
          ]
        : const <String>[];
    void pickTab(String picked) {
      // 选择页签里的短剧是短剧区列表，全屏流只走中间圆钮。
      if (kHmysUi && picked == 'drama') {
        requestDramaEntry(fullscreenFeed: false);
      }
      _selectTab(_pageTabIds.indexOf(picked));
    }

    final zoneLabel = kHmysUi ? kHmysZoneTabLabels[id] : null;
    if (zoneLabel != null) {
      return HomePage(
        scrollController: id == 'home' ? _homeScroll : null,
        lockedZoneLabel: zoneLabel,
        active: _pageTabIds[_index] == id,
        tabId: id,
        tabPickerIds: tabPickerIds,
        onPickTab: pickTab,
      );
    }
    return switch (id) {
      'home' => HomePage(scrollController: _homeScroll),
      // 短剧页左上悬浮「返回选择页签」药丸已删（用户 2026-12-14
      // 18:24 令），返回走底栏首槽返回按钮。
      'drama' => DramaPage(active: _pageTabIds[_index] == 'drama'),
      'actress' => _actressLibraryTab(),
      'live' => const LivePage(),
      // 空书架上的「去书城找书」切回首页 tab；收藏空态的「找短剧」
      // 切到短剧 tab。
      'library' => LibraryPage(
        onBrowse: () => setState(() => _index = _pageTabIds.indexOf('home')),
        onFindDrama: () {
          MusicMiniPlayerController.instance.leaveInline();
          setState(() => _index = _pageTabIds.indexOf('drama'));
        },
      ),
      // 网盘底部页签：顶部只显网盘分类（多媒体/自动化离线/账号管理）。
      'cloud' => CloudTabPage(
        tabPickerIds: tabPickerIds,
        onPickTab: kHmysUi ? pickTab : null,
      ),
      _ => const MinePage(),
    };
  }

  /// Degraded shell: the normal main UI with a banner on top saying the
  /// local service failed and some features are unavailable, plus a retry
  /// that really restarts the core and an offline-reading entry. Used when
  /// the backend never came up (e.g. its loopback port stayed held by a
  /// stale process) instead of blocking the whole app on a failure page.
  Widget _degradedShell(Widget shell) {
    final error = _backendError;
    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            Material(
              color: Theme.of(context).colorScheme.errorContainer,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                child: Row(
                  children: [
                    const Icon(LucideIcons.triangle_alert, size: 18),
                    const SizedBox(width: 8),
                    const Expanded(child: Text('本地服务启动失败，部分功能不可用')),
                    TextButton(
                      onPressed: _startBackend,
                      child: const Text('重试'),
                    ),
                    TextButton(
                      onPressed: () => Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => const CachedBooksPage(),
                        ),
                      ),
                      child: const Text('离线阅读'),
                    ),
                  ],
                ),
              ),
            ),
            if (error != null)
              // 报错可能很长（测试里 80 行）：直接放 Column 会溢出；
              // 用剩余高度滚动，长报错可滚着看，不顶掉下面的主界面。
              Flexible(
                child: SingleChildScrollView(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 24,
                      vertical: 4,
                    ),
                    child: Text(
                      error,
                      textAlign: TextAlign.center,
                      style: const TextStyle(fontSize: 12, color: Colors.red),
                    ),
                  ),
                ),
              ),
            Expanded(child: shell),
          ],
        ),
      ),
    );
  }

  /// 本地阅读数据降级态（LibraryStore/ShelfStore 真箱打不开、
  /// 以临时空箱兜底本会话）：主界面照常打开，顶一条横幅说明
  /// 历史与书架本会话为空、原数据未动，并给真重试（重新走
  /// 两库 init，密钥恢复后横幅自动消失）。与本地服务降级横幅
  /// （[_degradedShell]）同款式、两回事，可同时出现。
  bool get _localDataDegraded =>
      LibraryStore.instance.initDegraded || ShelfStore.instance.initDegraded;

  Future<void> _retryLocalData() async {
    try {
      await LibraryStore.instance.init();
    } catch (_) {
      // init 内部已降级处理；连临时箱都开不出时保留横幅现状。
    }
    try {
      await ShelfStore.instance.init();
    } catch (_) {}
    if (mounted) setState(() {});
  }

  Widget _localDataDegradedShell(Widget shell) {
    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            Material(
              color: Theme.of(context).colorScheme.errorContainer,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                child: Row(
                  children: [
                    const Icon(LucideIcons.triangle_alert, size: 18),
                    const SizedBox(width: 8),
                    const Expanded(
                      child: Text('本地阅读数据暂时打不开，历史与书架本会话为空（原数据未动）'),
                    ),
                    TextButton(
                      onPressed: () => unawaited(_retryLocalData()),
                      child: const Text('重试'),
                    ),
                  ],
                ),
              ),
            ),
            Expanded(child: shell),
          ],
        ),
      ),
    );
  }

  /// 给翻转切换包一层 3D 旋转（带透视的 rotateY）。
  Widget _flipWrap(Widget child) {
    return AnimatedBuilder(
      animation: _flipController,
      builder: (context, child) {
        final value = _flipController.value;
        final angle = value <= 0.5 ? value * math.pi : (1 - value) * math.pi;
        return Transform(
          transform: Matrix4.identity()
            ..setEntry(3, 2, 0.0015)
            ..rotateY(angle),
          alignment: Alignment.center,
          child: child,
        );
      },
      child: child,
    );
  }

  @override
  void dispose() {
    dramaLightPageNotifier.removeListener(_onDramaChromeChanged);
    startupLocalDataReady.removeListener(_onLocalDataReady);
    _bottomNavPrefs.removeListener(_onBottomNavChanged);
    DsBinaryPluginStore.instance.installedRevision.removeListener(
      _onDsModulesChanged,
    );
    VpmModuleStore.instance.installedRevision.removeListener(
      _onDsModulesChanged,
    );
    _homeScroll.dispose();
    _flipController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 本地服务后台启动（2026-12-22 用户令直接进界面）：
    // 没起好也不整屏「正在启动本地服务」，主界面先出，
    // 各页按自己的加载态等；真失败才顶横幅（[_degradedShell]），
    // 失败原因留在横幅里，重试点下去重新拉起核心。
    final backendDegraded = !_backendReady && _backendError != null;
    final Widget shell;
    if (isWindowsDesktop) {
      shell = ValueListenableBuilder<int>(
        valueListenable: desktopTab,
        builder: (context, index, _) {
          AudioFloatingRouteScope.configure(context, hidden: index == 1);
          return _flipWrap(
            LazyIndexedStack(
              index: index,
              children: [
                const HomePage(),
                DramaPage(active: index == 1),
                _actressLibraryTab(),
                const LivePage(),
                LibraryPage(
                  onBrowse: () => desktopTab.value = 0,
                  onFindDrama: () => desktopTab.value = 1,
                ),
                const MinePage(),
              ],
            ),
          );
        },
      );
    } else {
      AudioFloatingRouteScope.configure(
        context,
        hidden: _pageTabIds[_index] == 'drama',
      );
      final palette = HomePalette.of(context);
      final isDark = Theme.of(context).brightness == Brightness.dark;
      final isDramaTab = _pageTabIds[_index] == 'drama';
      // 短剧的推荐频道压在全屏视频流上，dock 用深色玻璃。
      final dramaOnVideo = isDramaTab && !dramaLightPageNotifier.value;
      // 墨水屏模式：本 build 由 Theme 变化触发重建（上面读了 Theme.of），
      // 这里直接读 notifier 当前值即可拿到最新开关，不另加监听。
      final eink = einkModeNotifier.value;
      // 第 27 轮背景全换补漏：全页已是魔蚁深紫蓝渐变底，底部导航 dock 与
      // 顶栏也必须走深底（墨水屏除外：白底黑字另有分支）。原来只在深色外观
      // 或短剧视频流时用深色 dock，浅色外观下是白底圆角条，与深底整页脱节。
      final glassDark =
          activeBackgroundPalette()?.dark ?? (!eink || isDark || dramaOnVideo);
      // OLED 纯黑只在深色外观下生效，浅色 / 墨水屏时该值为 false。
      final oled = oledActive();
      final editingNav = _editingNav;
      final navUnselectedColor = eink
          ? Colors.black
          : (activeBackgroundPalette()?.muted ??
                (glassDark
                    ? Colors.white.withValues(alpha: 0.65)
                    : palette.muted));
      // 皮肤决定底栏形态：仙侠（默认）是左右留白、四角全圆的浮动胶囊；霓虹
      // 是贴底通栏、只圆上两个角。墨水屏沿用浮动胶囊（纯黑白下不需要第二套
      // 形态，也免得贴底条与手势区打架）。
      final navTokens = AppSkinTokens(skinNotifier.value);
      final navFloating = navTokens.navFloating || eink;
      final navPadding = navFloating
          ? const EdgeInsets.fromLTRB(16, 0, 16, 8)
          : EdgeInsets.zero;
      final navRadius = navFloating
          ? BorderRadius.circular(28)
          : BorderRadius.vertical(top: Radius.circular(navTokens.navRadius));
      // 导航样式双版可切换（2026-12-16 用户令：鉴权版也要
      // 支持切换）：弧形导航底栏只留首页|短剧流(中间播放
      // 圆钮)|我的，长按中间圆钮弹出半圆弧转动选其余页签；
      // 分组底栏首页|多媒体|短剧(中间全屏流)|阅读|我的。
      // 默认鉴权版分组、测试版弧形，用户在底部导航管理或
      // 插件市场内核区切了就按用户选的走，当场生效。
      final Widget navBar =
          kHmysUi && _bottomNavPrefs.style == BottomNavStyle.arc
          ? ArcBottomNavBar(
              selectedId: _pageTabIds[_index],
              selectedColor: eink ? Colors.black : HomePalette.accent,
              unselectedColor: navUnselectedColor,
              indicatorColor: eink
                  ? Colors.black
                  : HomePalette.accent.withValues(
                      alpha: glassDark ? navTokens.navIndicatorAlpha : 0.12,
                    ),
              onSelect: (id) => _selectTab(_pageTabIds.indexOf(id)),
              onSelectDrama: (fullscreenFeed) {
                requestDramaEntry(fullscreenFeed: fullscreenFeed);
                _selectTab(_pageTabIds.indexOf('drama'));
              },
              // 弧两端与导航栏两边齐：浮动栏左右留白 16，
              // 通栏 0（用户令不用靠手机屏幕边缘）。
              arcSideInset: navFloating ? 16 : 0,
              navState: _bottomNavPrefs.state,
            )
          : kHmysUi
          ? GroupedBottomNavBar(
              selectedId: _pageTabIds[_index],
              selectedColor: eink ? Colors.black : HomePalette.accent,
              unselectedColor: navUnselectedColor,
              indicatorColor: eink
                  ? Colors.black
                  : HomePalette.accent.withValues(
                      alpha: glassDark ? navTokens.navIndicatorAlpha : 0.12,
                    ),
              onSelect: (id) => _selectTab(_pageTabIds.indexOf(id)),
              onSelectDrama: (fullscreenFeed) {
                requestDramaEntry(fullscreenFeed: fullscreenFeed);
                _selectTab(_pageTabIds.indexOf('drama'));
              },
              navState: _bottomNavPrefs.state,
              // 底栏模块钮逐个可隐藏（底部导航管理开关，
              // 只藏入口不卸载，默认全显）。
              moduleTabs: {
                for (final entry in _moduleTabs.entries)
                  entry.key: [
                    for (final tab in entry.value)
                      if (!_bottomNavPrefs.isModuleHidden(tab.id)) tab,
                  ],
              },
              onSelectModule: _openDsModule,
              onLongPressModule: (id) =>
                  unawaited(_confirmUninstallVpmModule(id)),
            )
          : EditableBottomNavBar(
              showLabels: true,
              tabs: bottomNavTabDefs(
                // 18 开关关：演员库底栏入口隐藏。
                bottomNavVisibleIdsFor(
                  _bottomNavPrefs.state,
                  adultEnabled: MidnightGate.activated.value,
                ),
                actressIconBuilder: (fallback) =>
                    ActressNavAvatarIcon(fallback: fallback),
              ),
              // 当前页页签已被隐藏时 _pageTabIds[_index] 不在可见列表里，
              // 控件内无页签命中即无选中态，不会崩。
              selectedId: _pageTabIds[_index],
              editing: editingNav,
              selectedColor: eink ? Colors.black : HomePalette.accent,
              selectedIconColor: eink ? Colors.white : HomePalette.accent,
              selectedLabelColor: eink
                  ? Colors.black
                  : (glassDark ? HomePalette.accent : palette.accentText),
              unselectedColor: navUnselectedColor,
              indicatorColor: eink
                  ? Colors.black
                  : HomePalette.accent.withValues(
                      alpha: glassDark ? navTokens.navIndicatorAlpha : 0.12,
                    ),
              onSelect: (id) => _selectTab(_pageTabIds.indexOf(id)),
              onEnterEdit: () => setState(() => _editingNav = true),
              onHide: (id) => unawaited(_onHideNavTab(id)),
              onMove: (id, target) =>
                  unawaited(_bottomNavPrefs.move(id, target)),
            );

      // 皮肤决定「深色 chrome」的色系：仙侠沿用魔蚁深紫 #1A0F3C；霓虹换成
      // 更冷的近黑紫，配玫红细线，与仙侠的紫金气质一眼区分开。
      // 仙侠沿用魔蚁深紫；霓虹近黑紫；Koreplay 用中性近黑灰。
      final skin = skinNotifier.value;
      // 九档主题色板优先于皮肤 chrome 色（全变口径）。
      final chromeFill =
          activeBackgroundPalette()?.dialog ??
          switch (skin) {
            AppSkin.neon => const Color(0xFF141021),
            AppSkin.koreplay => const Color(0xFF17181D),
            AppSkin.xianxia => moyiSheetFillNow,
          };
      final navFill =
          activeBackgroundPalette()?.dialog ??
          switch (skin) {
            AppSkin.neon => const Color(0xFF110C1D),
            AppSkin.koreplay => const Color(0xFF131418),
            AppSkin.xianxia => moyiSheetFillNow,
          };

      // 编辑态工具条：坐在 dock 上方的一条深色圆角条。
      final navEditBar = Container(
        decoration: BoxDecoration(
          color: chromeFill,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: moyiInkNow.withValues(alpha: 0.16),
            width: 0.8,
          ),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        child: Row(
          children: [
            Expanded(
              child: Text(
                '拖动排序 · 点 － 隐藏',
                style: TextStyle(fontSize: 12.5, color: moyiInkNow),
              ),
            ),
            // 「管理」按钮是「我的」页签被隐藏后的后路：移动端设置页入口
            // 只在「我的」页顶栏齿轮，「我的」隐藏后从那里够不着设置；
            // 长按底栏进编辑态、点这里仍能打开底部导航管理页恢复页签。
            TextButton(
              onPressed: () => Navigator.push(
                context,
                MaterialPageRoute<void>(
                  builder: (_) => const BottomNavManagePage(),
                ),
              ),
              child: const Text('管理'),
            ),
            TextButton(
              onPressed: () => setState(() => _editingNav = false),
              child: const Text('完成'),
            ),
          ],
        ),
      );

      // 静态半透明底：与毛玻璃同色，供短剧 tab 复用（短剧 tab 背后是每帧
      // 变化的视频流，BackdropFilter 每帧重算模糊，GPU 满负荷；该 tab 下
      // 用静态底，外观几乎不变；切出短剧 tab 后恢复毛玻璃）。OLED 纯黑直接
      // 用不透明的近黑底：纯黑画布上毛玻璃只会晕出一圈灰，还白白模糊每帧。
      // 第 27 轮背景全换补漏：其余 tab 的 dock 不再是白底（浅灰色圆角条），
      // 改实色深紫 moyiSheetFillNow，与顶栏统一；短剧视频流仍沿用原来的深色
      // 玻璃（背后是视频流，半透明 + 静态底是省 GPU 的做法，不动）。
      // 贴底通栏形态：底栏内容自己让开手势区（SafeArea 的 bottom 已关）。
      final restingBottomInset = navFloating
          ? 0.0
          : MediaQuery.paddingOf(context).bottom;
      // 玻璃拟态（2026-12-09 用户令「底部导航栏使用玻璃」）：此前已有
      // BackdropFilter，但填充是实色 navFill，模糊被实色盖住看不出玻璃。
      // 改半透明渐变填充（上亮下透）+ 高光细描边，内容从栏下透出；
      // 墨水屏仍实色白（下方分支），OLED 纯黑画布仍近黑实色，短剧
      // 视频流仍静态半透明底不跑模糊（省 GPU 口径不变）。
      final staticNavBar = Container(
        decoration: BoxDecoration(
          gradient: oled || dramaOnVideo
              ? null
              : LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    navFill.withValues(alpha: glassDark ? 0.62 : 0.72),
                    navFill.withValues(alpha: glassDark ? 0.45 : 0.58),
                  ],
                ),
          color: oled
              ? const Color(0xFF0C0C0E)
              : (dramaOnVideo
                    ? const Color(0xFF161619).withValues(alpha: 0.72)
                    : null),
          borderRadius: navRadius,
          border: navFloating
              ? Border.all(
                  color: moyiInkNow.withValues(alpha: 0.22),
                  width: 0.8,
                )
              : Border(
                  top: BorderSide(
                    color: palette.line.withValues(alpha: 0.9),
                    width: 0.8,
                  ),
                ),
        ),
        child: Padding(
          padding: EdgeInsets.only(bottom: restingBottomInset),
          child: navBar,
        ),
      );

      // 系统导航栏（Android 底部系统自绘的那条）按当前画布取色。Flutter 的
      // light / dark 两套预设都把它写成纯黑底 + 白图标，浅色页面下会在最底部
      // 留一条突兀的黑带；短剧只有视频流（推荐）背后是视频，仍用黑。
      // 第 27 轮背景全换补漏：各页已是魔蚁深紫蓝底，系统导航栏底色跟顶栏 /
      // 底部 dock 统一用实色深紫 moyiSheetFillNow，不再是浅色画布色；墨水屏除外。
      final lightSystemIcons = eink
          ? (dramaOnVideo || isDark)
          : (activeBackgroundPalette()?.dark ?? true);
      shell = Scaffold(
        // 壳层画布：透明顶栏（影视 / 我的页 AppBar）透出的是这里。浅色外观下
        // 主题画布是白色，顶栏“影视 / 游戏 / 分类”一行与状态栏下方就是那块
        // 浅色底（白字“分类”在上面发白）；全页已是魔蚁深紫蓝，壳层画布跟顶栏
        // 统一用实色深紫，墨水屏除外。
        backgroundColor: eink ? null : chromeFill,
        extendBody: true,
        // 状态栏图标亮度挂在壳层、按选中 tab 切换：短剧页是黑底视频流（官方
        // SeriesMallFragment 的透明顶栏直接压在 feed 上），深色图标在黑底上
        // 整条状态栏都看不见，必须浅色；其余三页浅色底用深色。样式放壳层而不是
        // 各页内部，是因为 IndexedStack 里未选中的页不参与绘制，页内
        // AnnotatedRegion 切走后会残留上一个页的样式。
        // 第 27 轮背景全换补漏：各页顶栏已是深底，状态栏图标一律浅色才看得清
        // （墨水屏白底除外，仍按原来的深色图标）。
        body: AnnotatedRegion<SystemUiOverlayStyle>(
          value:
              (lightSystemIcons
                      ? SystemUiOverlayStyle.light
                      : SystemUiOverlayStyle.dark)
                  .copyWith(
                    systemNavigationBarColor: dramaOnVideo
                        ? Colors.black
                        : (eink ? palette.canvas : chromeFill),
                    systemNavigationBarDividerColor: dramaOnVideo
                        ? Colors.black
                        : (eink ? palette.canvas : chromeFill),
                    systemNavigationBarIconBrightness: lightSystemIcons
                        ? Brightness.light
                        : Brightness.dark,
                  ),
          child: _flipWrap(
            LazyIndexedStack(
              index: _index,
              // 页栈按页签 id 建页：正式序与鸿蒙影视实验序（小说/
              // 影视/漫画/听书进底栏）共用一份映射，下标恒对位。
              children: [for (final id in _pageTabIds) _pageForTab(id)],
            ),
          ),
        ),
        bottomNavigationBar: SafeArea(
          top: false,
          left: false,
          right: false,
          // 贴底通栏（霓虹皮肤）时底部安全区不再由 SafeArea 推上面，改成
          // 底栏自己的内边距，否则手势条下方会露出一条画布色缝。
          bottom: navFloating,
          child: Padding(
            padding: navPadding,
            child: RepaintBoundary(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (editingNav) navEditBar,
                  if (editingNav) const SizedBox(height: 8),
                  Container(
                    decoration: BoxDecoration(
                      borderRadius: navRadius,
                      // 贴底形态没有悬浮阴影，改用一条顶边把底栏和内容分开。
                      border: navFloating
                          ? null
                          : Border(
                              top: BorderSide(
                                color: palette.line.withValues(alpha: 0.9),
                                width: 0.8,
                              ),
                            ),
                      // 墨水屏：阴影是灰阶 + 刷新残影来源，直接去掉，改用实线边框。
                      boxShadow: eink || !navFloating
                          ? null
                          : [
                              BoxShadow(
                                color: Colors.black.withValues(
                                  alpha: glassDark ? 0.38 : 0.08,
                                ),
                                blurRadius: 22,
                                offset: const Offset(0, 8),
                              ),
                              BoxShadow(
                                color: HomePalette.accent.withValues(
                                  alpha: glassDark ? 0.06 : 0.03,
                                ),
                                blurRadius: 14,
                                offset: const Offset(0, 2),
                              ),
                            ],
                    ),
                    child: ClipRRect(
                      borderRadius: navRadius,
                      // 实验版（用户 2026-12-14 18:28 令「底部导航栏
                      // 全部使用透明玻璃」）：主/组内底栏、短剧全屏流、
                      // OLED、墨水屏全走透明玻璃外壳，无实色例外。
                      // 正式版口径不变：墨水屏实色；短剧 tab 背后是每帧
                      // 变化的视频流，BackdropFilter 每帧重算模糊 GPU
                      // 满负荷，改同色静态半透明底，切出后恢复毛玻璃。
                      child: kHmysUi
                          ? GroupedGlassNavShell(
                              borderRadius: navRadius,
                              bottomInset: restingBottomInset,
                              child: navBar,
                            )
                          : eink
                          ? Container(
                              decoration: BoxDecoration(
                                color: Colors.white,
                                borderRadius: navRadius,
                                border: Border.all(
                                  color: Colors.black,
                                  width: 0.8,
                                ),
                              ),
                              child: navBar,
                            )
                          : isDramaTab || oled
                          ? staticNavBar
                          : BackdropFilter(
                              filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                              child: staticNavBar,
                            ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }
    final wrapped = _localDataDegraded ? _localDataDegradedShell(shell) : shell;
    return backendDegraded ? _degradedShell(wrapped) : wrapped;
  }
}
