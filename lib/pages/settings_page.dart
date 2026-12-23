import '../services/desktop_platform.dart';
import '../widgets/desktop_settings_body.dart';
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_lucide/flutter_lucide.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';

import '../services/app_skin.dart';
import '../services/app_theme.dart';
import '../services/audio_preferences.dart';
import '../services/native_player.dart';
import '../services/player_enhance.dart';
import '../services/builtin_core_mode.dart';
import '../services/source_registry.dart';
import '../services/yck_book_source_import.dart';
import '../services/file_text_picker.dart';
import '../services/book_open_preferences.dart';
import '../services/episode_still_preferences.dart';
import '../services/film_strip_preview_preferences.dart';
import '../services/library_store.dart';
import '../services/live_settings.dart';
import '../services/midnight_gate.dart';
import '../services/player_menu_preferences.dart';
import '../services/subtitle_online.dart';
import '../services/site_health.dart';
import '../cloud_drive/cloud_drive_screen.dart';
import '../cloud_drive/pan_scrape_auto_queue.dart';
import '../cloud_drive/pan_scrape_settings.dart';
import '../cloud_drive/pan_scrape_settings_page.dart';
import '../widgets/settings/settings_glass_card.dart';
import '../widgets/settings/settings_widgets.dart';
import '../widgets/series_detail/moyi_detail_theme.dart';
import 'api_service_page.dart';
import 'bottom_nav_manage_page.dart';
import 'app_update_page.dart';
import 'bytevc2_verify_page.dart';
import 'cached_books_page.dart';
import 'cached_dramas_page.dart';
import 'content_filter_page.dart';
import 'download_manager_page.dart';
import 'hongguo_device_page.dart';
import 'juduoxing_page.dart';
import 'hongguo_login_page.dart';
import 'hongguo_route_status_page.dart';
import 'library_backup_page.dart';
import 'onekey_py_page.dart';
import 'plugin_manager_page.dart';
import 'settings_category_page.dart';
import 'source_management_page.dart';
import 'system_tts_settings_page.dart';
import 'text_replacement_page.dart';
import 'package:fqapp/widgets/xp/xp_dialog.dart';
import '../widgets/xp/xp_window_kit.dart';
import '../widgets/xp/xp_dialog_shell.dart';

/// 书源导入结果文案：带页签分流计数（小说/漫画/听书/影视各
/// 几个，用户 2026-12-20 令导入自动匹配页签，导完明示去向）。
String _bookImportSummary(List<SourceEntry> entries) {
  final byType = <String, int>{};
  for (final entry in entries) {
    final label = entry.contentType.label;
    byType[label] = (byType[label] ?? 0) + 1;
  }
  final detail = byType.entries.map((e) => '${e.key}${e.value}').join('、');
  return '已导入 ${entries.length} 个书源${detail.isEmpty ? '' : '（$detail）'}';
}

/// Settings home: two-column macaron glass category cards (user order
/// 2026-12-12, colors after the reference screenshots). Each category
/// opens its own CommonSetting-style page; desktop keeps its body.
class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    // 开关读的是 ValueNotifier：先把持久化的值读出来，读到后自动重绘。
    unawaited(BookOpenPreferences.instance.load());
    unawaited(LiveSettingsStore.instance.load());
    final categories = <SettingsCategory>[
      SettingsCategory(
        icon: LucideIcons.palette,
        title: '外观',
        subtitle: '主题风格、主题模式、OLED 纯黑、背景主题',
        // 用 builder 而不是固定 items：切到深色 / 切回浅色后，分类页重建
        // 时会重新判定，OLED 行不必退出重进就能出现或消失。
        // 播放页布局已按改造批迁进播放器「更多」菜单（设置值不丢、
        // 仍是 PlayerLayoutPreferences 同一支偏好）。
        itemsBuilder: (context) => [
          _themeModeItem(),
          _skinItem(),
          if (isDarkAppearance(
            systemBrightness: MediaQuery.platformBrightnessOf(context),
          ))
            _oledModeItem(),
          _backgroundItem(),
          _backgroundAnimationItem(),
          _episodeStillsItem(),
          _filmStripPreviewItem(),
          _autoSubtitleItem(),
          _subtitleVisibleItem(),
          _adultContentItem(),
          _contentFilterItem(),
          if (!isWindowsDesktop)
            SettingsItem(
              icon: LucideIcons.layout_grid,
              title: '底部导航管理',
              subtitle: '切换分组/弧形导航，排序、隐藏与恢复底栏页签',
              onTap: (context, _) => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const BottomNavManagePage()),
              ),
            ),
        ],
      ),
      SettingsCategory(
        icon: LucideIcons.book_open,
        title: '阅读',
        subtitle: '阅读入口、正文替换',
        items: [
          _shelfDirectReaderItem(),
          _discoverDirectReaderItem(),
          SettingsItem(
            icon: LucideIcons.replace,
            title: '正文替换',
            subtitle: '自定义普通文本或正则替换规则',
            onTap: (context, _) => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const TextReplacementPage()),
            ),
          ),
        ],
      ),
      SettingsCategory(
        icon: LucideIcons.headphones,
        title: '听书',
        subtitle: '后台播放、通知栏控制与系统朗读',
        items: [
          _backgroundAudioItem(),
          if (!isWindowsDesktop) _audioCapsuleItem(),
          if (!isWindowsDesktop) _audioRateEngineItem(),
          SettingsItem(
            icon: LucideIcons.mic,
            title: '系统朗读',
            subtitle: '选择 TTS 引擎与语速，支持本地书',
            onTap: (context, setState) => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const SystemTtsSettingsPage()),
            ),
          ),
        ],
      ),
      SettingsCategory(
        icon: LucideIcons.film,
        title: '短剧',
        subtitle: '工具',
        // 播放相关六行（默认静音/跳片头片尾/去广告/自动回退/悬浮窗/
        // 视频解码器）已按改造批迁进播放器「更多」菜单，设置值不丢、
        // 仍走各自原偏好；这里只留 bytevc2 验证这个工具入口（不搬）。
        // 直播设置整类同批摘除：解码行与播放器菜单重复、睡眠默认
        // 迁进直播全屏页的定时弹窗（同一支 LiveSettingsStore 偏好）。
        items: [
          // 内置核心状态（2026-12-09 定版）：默认空壳只番茄红果，
          // 核心从插件市场内核类安装/卸载切换，这里只报状态与去向。
          SettingsItem(
            icon: LucideIcons.package,
            title: '内置核心',
            subtitle: BuiltinCoreMode.isCoreInstalled
                ? '已安装：内置站全开（卸载回空壳）'
                : '空壳模式：只番茄红果，去「我的 → 插件市场 → 内核」安装全开',
            onTap: (context, _) {},
          ),
          if (!isWindowsDesktop)
            SettingsItem(
              icon: LucideIcons.file_video_camera,
              title: 'bytevc2 转码验证',
              subtitle: '验随包转码器在本机能否落盘、执行与真转码（43 轮验证）',
              onTap: (context, _) => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const Bytevc2VerifyPage()),
              ),
            ),
          SettingsItem(
            icon: LucideIcons.route,
            title: '红果线路与协议',
            subtitle: '线路与协议参数自动同步状态，可手动同步',
            onTap: (context, _) => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const HongguoRouteStatusPage()),
            ),
          ),
          if (!isWindowsDesktop) _audioOutputItem(),
        ],
      ),
      SettingsCategory(
        icon: LucideIcons.user,
        title: '账号',
        subtitle: '红果账号登录、云端收藏与续播',
        items: [
          SettingsItem(
            icon: LucideIcons.user,
            title: '红果账号',
            subtitle: '手机号登录 / 扫码登录，云端收藏、历史与预约',
            onTap: (context, _) => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const HongguoLoginPage()),
            ),
          ),
          // TG 鉴权入口已删（2026-12-16 用户令 app 内那个 tg 鉴权
          // 删掉不要显示出来）：鉴权走机器人分发个人包注入免输入，
          // 设置里不再显示 TG 鉴权。后台鉴权门与未验证全屏页保留，
          // 只摘显示入口，不动鉴权机制。
          SettingsItem(
            icon: LucideIcons.smartphone,
            title: '红果设备身份',
            subtitle: '播放信息为空 / 被限流时检测与重置',
            onTap: (context, _) => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const HongguoDevicePage()),
            ),
          ),
        ],
      ),
      SettingsCategory(
        icon: LucideIcons.cloud,
        title: '网盘',
        subtitle: '网盘登录与管理、刮削设置与刮削日志导出',
        items: [
          SettingsItem(
            icon: LucideIcons.cloud,
            title: '网盘登录与管理',
            subtitle: '115 / 夸克 / 阿里 / 百度 / 移动云盘统一在这里登录',
            onTap: (context, _) => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const CloudDriveScreen()),
            ),
          ),
          SettingsItem(
            icon: LucideIcons.settings_2,
            title: '网盘刮削设置',
            subtitle: '启动刮削、站点勾选、刮削日志导出',
            onTap: (context, _) => unawaited(_openPanScrapeSettings(context)),
          ),
        ],
      ),
      SettingsCategory(
        icon: LucideIcons.list,
        title: '站源',
        subtitle: '内置短剧、自定义与导入站源的开关与检测',
        items: [
          SettingsItem(
            icon: LucideIcons.list,
            title: '站源管理',
            subtitle: '开关站源、检测可用性、添加 MacCMS 与远程 JSON 站源',
            onTap: (context, _) => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const SourceManagementPage()),
            ),
          ),
          SettingsItem(
            icon: LucideIcons.wand_sparkles,
            title: '一键写PY',
            subtitle: '输网址自动生成 py 并导入站源管理',
            onTap: (context, _) => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const OneKeyPyPage()),
            ),
          ),
          _siteHealthEnabledItem(),
          _siteHealthPickerSortItem(),
          _siteHealthClearItem(),
        ],
      ),
      SettingsCategory(
        icon: LucideIcons.book_open,
        title: '书源',
        subtitle: '导入阅读书源（JSON / py 文件）',
        items: [
          SettingsItem(
            icon: LucideIcons.book_plus,
            title: '书源导入',
            subtitle: '选择 JSON / py 文件或粘贴远程地址导入，自动识别',
            onTap: (context, _) => _showBookSourceImportDialog(context),
          ),
          SettingsItem(
            icon: LucideIcons.book_down,
            title: 'JSON 书源导入',
            subtitle: '选择 JSON 文件导入，支持单个或数组',
            onTap: (context, _) =>
                _showBookSourceImportDialog(context, jsonOnly: true),
          ),
          SettingsItem(
            icon: LucideIcons.library_big,
            title: '书源仓库第一页一键导入',
            subtitle: '源仓库阅读书源第一页全部导入，已导入的自动跳过',
            onTap: (context, _) => _importYckFirstPage(context),
          ),
        ],
      ),
      SettingsCategory(
        icon: LucideIcons.database,
        title: '数据',
        subtitle: '备份与恢复、缓存、阅读与播放历史',
        items: [
          SettingsItem(
            icon: LucideIcons.database,
            title: '备份与导入',
            subtitle: '一键全量备份/恢复（插件站点不用重装）、书架导入',
            onTap: (context, setState) => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const LibraryBackupPage()),
            ),
          ),
          SettingsItem(
            icon: LucideIcons.download,
            title: '下载管理',
            subtitle: '小说 / 听书 / 短剧下载任务统一暂停、继续与重试',
            onTap: (context, setState) => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const DownloadManagerPage()),
            ),
          ),
          SettingsItem(
            icon: LucideIcons.bookmark,
            title: '小说离线缓存',
            subtitle: '离线续读、查看占用和清理缓存',
            onTap: (context, setState) => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const CachedBooksPage()),
            ),
          ),
          SettingsItem(
            icon: LucideIcons.clapperboard,
            title: '短剧离线缓存',
            subtitle: '短剧下载、离线播放和清理缓存',
            onTap: (context, setState) => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const CachedDramasPage()),
            ),
          ),
          _clearHistItem(),
        ],
      ),
      SettingsCategory(
        icon: LucideIcons.package,
        title: '书源插件（WASM）',
        subtitle: 'WASM 书源插件导入/商店/管理，与插件市场站点包分开',
        pageBuilder: (_) => const PluginManagerPage(),
        items: const [],
      ),
      SettingsCategory(
        icon: LucideIcons.sparkles,
        title: '聚多星',
        subtitle: '抖音/小红书/剧场/阅读/漫画/听书聚合，页内播放',
        pageBuilder: (_) => const JuduoxingPage(),
        items: const [],
      ),
      SettingsCategory(
        icon: LucideIcons.cpu,
        title: '服务',
        subtitle: '本地接口地址与可用端点',
        pageBuilder: (_) => const ApiServicePage(),
        items: const [],
      ),
      // 关于直达软件更新页（用户2026-12-18令）：原中间页只有一张
      // 「软件更新」卡、下方全空，多一层点击，删掉。
      SettingsCategory(
        icon: LucideIcons.info,
        title: '关于',
        subtitle: '软件更新与版本',
        pageBuilder: (_) => const AppUpdatePage(),
        items: const [],
      ),
    ];

    return SettingsScaffold(
      title: '设置',
      body: isWindowsDesktop
          ? DesktopSettingsBody(categories: categories)
          : GridView.builder(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 20),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 2,
                mainAxisSpacing: 14,
                crossAxisSpacing: 14,
                childAspectRatio: 1.32,
              ),
              itemCount: categories.length,
              itemBuilder: (context, index) {
                final cat = categories[index];
                return SettingsGlassCard(
                  icon: cat.icon,
                  title: cat.title,
                  subtitle: cat.subtitle,
                  palette: settingsGlassPaletteAt(index),
                  onTap: () => _openCategory(context, cat),
                );
              },
            ),
    );
  }

  static Future<void> _openPanScrapeSettings(BuildContext context) async {
    final initial = await PanScrapeSettingsStore().load();
    if (!context.mounted) return;
    final next = await Navigator.push<PanScrapeSettings>(
      context,
      MaterialPageRoute(
        builder: (_) => PanScrapeSettingsPage(initial: initial),
      ),
    );
    if (next != null) {
      await PanScrapeAutoBootstrap.reloadSettings(next);
    }
  }

  static void _openCategory(BuildContext context, SettingsCategory cat) {
    final pageBuilder = cat.pageBuilder;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder:
            pageBuilder ??
            (_) => SettingsCategoryPage(
              title: cat.title,
              items: cat.items,
              itemsBuilder: cat.itemsBuilder,
            ),
      ),
    );
  }

  // ── 书源 ──────────────────────────────────────────────────────────────

  /// 书源导入：选 JSON / py 文件导入，或在输入框粘贴远程书源地址。
  /// 导入时优先用输入框里的内容，按 classifyBookSourceInput 识别：
  /// http(s) 链接走远程拉取（.py 地址走 py 书源），JSON 对象/数组
  /// 直接导入，py 源码走 addPyBookImport 归阅读区。导入后在站源
  /// 管理与对应阅读区可见。
  Future<void> _showBookSourceImportDialog(
    BuildContext context, {
    bool jsonOnly = false,
  }) async {
    var text = '';
    var pickedName = '';
    // 选文件失败的文案：直接写在弹窗里（弹窗盖在页上，SnackBar 会被
    // 弹窗挡住看不见），与“选文件失败：原因”同款前缀。
    var pickError = '';
    final urlController = TextEditingController();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => XpAlertDialog(
          title: Text(jsonOnly ? 'JSON 书源导入' : '书源导入'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              OutlinedButton.icon(
                onPressed: () async {
                  try {
                    final picked = await pickTextFile(
                      label: jsonOnly ? 'JSON' : 'JSON / py',
                      extensions: jsonOnly ? ['json'] : ['json', 'py'],
                    );
                    if (picked == null) return;
                    setDialogState(() {
                      text = picked.content;
                      pickedName = picked.name;
                      pickError = '';
                    });
                  } catch (e) {
                    setDialogState(() => pickError = '选文件失败：$e');
                  }
                },
                icon: const Icon(Icons.folder_open),
                label: Text(jsonOnly ? '选择 JSON 文件' : '选择 JSON / py 文件'),
              ),
              const SizedBox(height: 8),
              Text(
                pickedName.isEmpty ? '未选择文件' : '已选：$pickedName',
                style: const TextStyle(fontSize: 12),
              ),
              if (pickError.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(
                  pickError,
                  style: TextStyle(
                    fontSize: 12,
                    color: XpPalette.destructiveInk,
                  ),
                ),
              ],
              if (!jsonOnly) ...[
                const SizedBox(height: 12),
                TextField(
                  controller: urlController,
                  keyboardType: TextInputType.url,
                  decoration: const InputDecoration(
                    labelText: '远程书源地址',
                    hintText: '粘贴远程书源地址 http(s)://…（.json / .py / 听书插件包 .zip）',
                    border: OutlineInputBorder(),
                  ),
                  onChanged: (_) => setDialogState(() {}),
                ),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: (text.isEmpty && urlController.text.trim().isEmpty)
                  ? null
                  : () => Navigator.of(dialogContext).pop(true),
              child: const Text('导入'),
            ),
          ],
        ),
      ),
    );
    final typed = urlController.text.trim();
    urlController.dispose();
    if (confirmed != true || !context.mounted) return;
    // 优先用输入框里的内容（远程地址或 JSON），没填才用选中的文件内容。
    final effective = typed.isNotEmpty ? typed : text;
    final registry = SourceRegistry.instance;
    try {
      if (jsonOnly) {
        final trimmed = effective.trim();
        if (!trimmed.startsWith('{') && !trimmed.startsWith('[')) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('所选文件不是 JSON 书源（单个或数组）')),
          );
          return;
        }
        final entries = await registry.addLegadoImport(effective);
        if (!context.mounted) return;
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(_bookImportSummary(entries))));
        return;
      }
      switch (classifyBookSourceInput(effective)) {
        case BookSourceImportKind.invalid:
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('输入内容不是有效的书源')));
        case BookSourceImportKind.remote:
          final entries = await registry.addLegadoRemote(effective.trim());
          if (!context.mounted) return;
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(_bookImportSummary(entries))));
        case BookSourceImportKind.json:
          final entries = await registry.addLegadoImport(effective);
          if (!context.mounted) return;
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(_bookImportSummary(entries))));
        case BookSourceImportKind.py:
          final base = pickedName
              .split('/')
              .last
              .split('\\')
              .last
              .replaceAll(RegExp(r'\.py$', caseSensitive: false), '');
          final entry = await registry.addPyBookImport(
            effective,
            name: typed.isEmpty ? base : '',
            fileBaseName: base.isEmpty ? null : base,
          );
          if (!context.mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                '已导入 py 书源「${entry.name}」（${entry.contentType.label}区）',
              ),
            ),
          );
        case BookSourceImportKind.remoteShunZip:
          final entries = await registry.addShunBundleRemote(effective.trim());
          if (!context.mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('已导入听书插件包 ${entries.length} 个源（听书区）'),
            ),
          );
        case BookSourceImportKind.remotePy:
          final entry = await registry.addPyBookRemote(effective.trim());
          if (!context.mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                '已导入 py 书源「${entry.name}」（${entry.contentType.label}区）',
              ),
            ),
          );
      }
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('导入失败：$e')));
    }
  }

  /// 书源仓库第一页一键导入（用户 2026-12-15 令）：拉源仓库阅读
  /// 书源第一页全部条目逐条导入，进度弹窗实时报条数，导完报
  /// 新导入/跳过/失败计数；已导入的自动跳过，可重复点补失败条。
  Future<void> _importYckFirstPage(BuildContext context) async {
    final progress = ValueNotifier<String>('正在拉取书源仓库第一页…');
    var dialogOpen = true;
    final dialogFuture = showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => XpAlertDialog(
        title: const Text('书源仓库第一页一键导入'),
        content: Row(
          children: [
            const SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: ValueListenableBuilder<String>(
                valueListenable: progress,
                builder: (_, value, _) => Text(value),
              ),
            ),
          ],
        ),
      ),
    ).whenComplete(() => dialogOpen = false);
    try {
      final result = await YckBookSourceImporter().importFirstPage(
        registry: SourceRegistry.instance,
        onProgress: (done, total) => progress.value = '正在导入第一页书源 $done/$total…',
      );
      if (dialogOpen && context.mounted) Navigator.of(context).pop();
      await dialogFuture;
      if (!context.mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(result.summary)));
    } catch (e) {
      if (dialogOpen && context.mounted) Navigator.of(context).pop();
      await dialogFuture;
      if (!context.mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('书源仓库导入失败：$e')));
    } finally {
      progress.dispose();
    }
  }

  // ── 外观 ──────────────────────────────────────────────────────────────

  /// 主题风格：整套界面换皮——不只是换一个主色，卡片圆角与描边、顶栏
  /// 排版（居中 / 左对齐）、底栏形态（浮动胶囊 / 贴底通栏）都各走一套。
  /// 切换即时生效，且与「主题模式」「背景主题」互不影响。
  SettingsItem _skinItem() => SettingsItem(
    icon: LucideIcons.palette,
    title: '主题风格',
    subtitle: '整套界面换皮：配色、卡片、顶栏与底栏形态一起换',
    trailingBuilder: (context) => ListenableBuilder(
      listenable: skinNotifier,
      builder: (context, _) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            appSkinLabel(skinNotifier.value),
            style: TextStyle(fontSize: 13, color: moyiMutedOnDark),
          ),
          const SizedBox(width: 4),
          Icon(LucideIcons.chevron_right, size: 18, color: moyiMutedOnDark),
        ],
      ),
    ),
    onTap: (context, setState) => _showSkinDialog(context),
  );

  Future<void> _showSkinDialog(BuildContext context) async {
    final selected = await showDialog<AppSkin>(
      context: context,
      builder: (c) => XpSimpleDialog(
        backgroundColor: moyiSheetFillNow,
        title: const Text('主题风格'),
        children: [
          RadioGroup<AppSkin>(
            groupValue: skinNotifier.value,
            onChanged: (v) {
              if (v != null) Navigator.pop(c, v);
            },
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final skin in AppSkin.values)
                  RadioListTile<AppSkin>(
                    value: skin,
                    title: Row(
                      children: [
                        Text(
                          appSkinLabel(skin),
                          style: const TextStyle(color: Colors.white),
                        ),
                        const SizedBox(width: 8),
                        // 三颗色点：让用户不进退出就能看出两套的配色差。
                        for (final color in _skinSwatches(skin))
                          Container(
                            width: 12,
                            height: 12,
                            margin: const EdgeInsets.only(right: 3),
                            decoration: BoxDecoration(
                              color: color,
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: Colors.white.withValues(alpha: 0.25),
                                width: 0.6,
                              ),
                            ),
                          ),
                      ],
                    ),
                    subtitle: Text(
                      appSkinDescription(skin),
                      style: TextStyle(color: moyiMutedOnDark),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
    if (selected == null || !context.mounted) return;
    await _setSkin(context, selected);
  }

  /// 预览用色点：主色、辅色、卡片底色（取深色档，弹窗本身是深色底）。
  List<Color> _skinSwatches(AppSkin skin) {
    final dark = AppSkinPalette(skin, dark: true);
    return [dark.accent, dark.secondary, dark.surface];
  }

  /// 皮肤落盘：写入后 MaterialApp / 首页 / 底栏按新皮肤重建；写盘失败只
  /// 提示不保存，界面仍按新皮肤显示（与其它外观偏好同口径）。
  Future<void> _setSkin(BuildContext context, AppSkin skin) async {
    skinNotifier.value = skin;
    try {
      final sp = await SharedPreferences.getInstance();
      if (!await sp.setString(appSkinKey, appSkinName(skin))) {
        throw StateError('Skin preference was not saved');
      }
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('主题风格已切换，但未能保存')));
      }
    }
  }

  /// 主题模式（参考 legado 的 themeMode）：跟随系统 / 浅色 / 深色 / 墨水屏
  /// 四选一，墨水屏既然也是一种外观就并进这个入口，不再单列一个开关。
  SettingsItem _themeModeItem() => SettingsItem(
    icon: LucideIcons.sun_moon,
    title: '主题模式',
    trailingBuilder: (context) => ListenableBuilder(
      listenable: Listenable.merge([themeModeNotifier, einkModeNotifier]),
      builder: (context, _) {
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              _appearance.label,
              style: TextStyle(fontSize: 13, color: moyiMutedOnDark),
            ),
            const SizedBox(width: 4),
            Icon(LucideIcons.chevron_right, size: 18, color: moyiMutedOnDark),
          ],
        );
      },
    ),
    onTap: (context, setState) => _showThemeModeDialog(context),
  );

  /// 当前外观：墨水屏优先级最高（深色反白在墨水屏上残影最重），
  /// 没有开墨水屏时再按深色模式取值。
  _AppearanceChoice get _appearance {
    if (einkModeNotifier.value) return _AppearanceChoice.eink;
    switch (themeModeNotifier.value) {
      case ThemeMode.light:
        return _AppearanceChoice.light;
      case ThemeMode.dark:
        return _AppearanceChoice.dark;
      case ThemeMode.system:
        return _AppearanceChoice.system;
    }
  }

  Future<void> _showThemeModeDialog(BuildContext context) async {
    final selected = await showDialog<_AppearanceChoice>(
      context: context,
      builder: (c) => XpSimpleDialog(
        backgroundColor: moyiSheetFillNow,
        title: const Text('主题模式'),
        children: [
          RadioGroup<_AppearanceChoice>(
            groupValue: _appearance,
            onChanged: (v) {
              if (v != null) Navigator.pop(c, v);
            },
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final choice in _AppearanceChoice.values)
                  RadioListTile<_AppearanceChoice>(
                    value: choice,
                    title: Text(
                      choice.label,
                      style: const TextStyle(color: Colors.white),
                    ),
                    subtitle: choice == _AppearanceChoice.eink
                        ? Text(
                            '纯黑白、无毛玻璃、无过渡动画，适合墨水屏设备',
                            style: TextStyle(color: moyiMutedOnDark),
                          )
                        : null,
                  ),
              ],
            ),
          ),
        ],
      ),
    );
    if (selected == null || !context.mounted) return;
    await _setAppearance(context, selected);
  }

  /// 主题模式落盘：浅色 / 深色 / 跟随系统写 theme_mode，墨水屏另存
  /// eink_mode。选墨水屏时保留原先的浅色 / 深色值，退出墨水屏能回到它。
  Future<void> _setAppearance(
    BuildContext context,
    _AppearanceChoice choice,
  ) async {
    final eink = choice == _AppearanceChoice.eink;
    final mode = switch (choice) {
      _AppearanceChoice.system => ThemeMode.system,
      _AppearanceChoice.light => ThemeMode.light,
      _AppearanceChoice.dark => ThemeMode.dark,
      _AppearanceChoice.eink => themeModeNotifier.value,
    };
    einkModeNotifier.value = eink;
    themeModeNotifier.value = mode;
    // 墨水屏恒为浅色外观，OLED 纯黑无从生效：一并关掉，否则以后切回深色
    // 会被上一次的纯黑默默接管。
    if (eink) oledModeNotifier.value = false;
    try {
      final sp = await SharedPreferences.getInstance();
      final modeSaved = await sp.setString(themeModeKey, mode.name);
      final einkSaved = await sp.setBool(einkModeKey, eink);
      final oledSaved = eink ? await sp.setBool(oledModeKey, false) : true;
      if (!modeSaved || !einkSaved || !oledSaved) {
        throw StateError('Appearance preference was not saved');
      }
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('外观已更新，但未能保存')));
      }
    }
  }

  /// 选集剧照：影视区详情页的选集从「集名小格」换成 16:9 剧照瓦片
  /// （集自带图 → 刮削到的该集剧照 → 本片剧照池按集号轮流）。
  /// 图多更吃流量，所以留这一个开关；关掉立刻回集名小格。
  SettingsItem _episodeStillsItem() => SettingsItem(
    icon: LucideIcons.images,
    title: '选集剧照',
    subtitle: '影视区详情页的选集显示剧照图，关掉回到集名格子',
    trailingBuilder: (context) => ValueListenableBuilder<bool>(
      valueListenable: EpisodeStillPreferences.instance.showStills,
      builder: (context, value, _) => SettingsSwitch(
        value: value,
        semanticLabel: '选集剧照',
        onChanged: (v) =>
            unawaited(EpisodeStillPreferences.instance.setShowStills(v)),
      ),
    ),
    onTap: (context, setState) => unawaited(
      EpisodeStillPreferences.instance.setShowStills(
        !EpisodeStillPreferences.instance.showStills.value,
      ),
    ),
  );

  /// 播放预览总开关（用户 2026-12-09 令）：封面卡内预览、胶片带
  /// 预览、首页轮播预览共用一个开关。默认开；关掉全部不自动
  /// 预览只显示封面（在播的即时停），开恢复现行口径。
  SettingsItem _filmStripPreviewItem() => SettingsItem(
    icon: LucideIcons.film,
    title: '播放预览',
    subtitle: '封面/胶片带/首页轮播自动静音预览，关掉只显示封面',
    trailingBuilder: (context) => ValueListenableBuilder<bool>(
      valueListenable: FilmStripPreviewPreferences.instance.enabled,
      builder: (context, value, _) => SettingsSwitch(
        value: value,
        semanticLabel: '播放预览',
        onChanged: (v) =>
            unawaited(FilmStripPreviewPreferences.instance.set(v)),
      ),
    ),
    onTap: (context, setState) => unawaited(
      FilmStripPreviewPreferences.instance.set(
        !FilmStripPreviewPreferences.instance.enabled.value,
      ),
    ),
  );

  /// 音频输出设备（批7 核对）：媒体路由由安卓系统策略决定
  /// （蓝牙/有线接入即自动切、断开回扬声器），应用内没有可靠
  /// 的强制切换口径（多内核播放器各走各的音频链，强切只会
  /// 一半生效）。这里如实呈现当前可用输出 + 跟随系统说明，
  /// 并给跳系统声音设置的入口，不做假选择器。
  SettingsItem _audioOutputItem() => SettingsItem(
    icon: LucideIcons.volume_2,
    title: '音频输出设备',
    subtitle: '跟随系统路由（扬声器/蓝牙/有线自动切换）',
    onTap: (context, _) => unawaited(_showAudioOutputDialog(context)),
  );

  Future<void> _showAudioOutputDialog(BuildContext context) async {
    final types = await NativePlayer.listAudioOutputTypes();
    if (!context.mounted) return;
    final kinds = summarizeAudioOutputs(types);
    final available = kinds.isEmpty
        ? '当前读不到可用输出设备（系统未返回）'
        : '当前可用：${kinds.map(audioOutputKindLabel).join('、')}';
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('音频输出设备'),
        content: Text(
          '$available\n\n'
          '播放声音走哪条输出由系统决定：连上蓝牙耳机/有线耳机'
          '自动切过去，断开自动回扬声器，本应用跟随系统路由。\n\n'
          '想改默认输出或蓝牙设备，去系统声音设置里调。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('知道了'),
          ),
          FilledButton(
            onPressed: () async {
              Navigator.pop(dialogContext);
              final opened = await NativePlayer.openSoundSettings();
              if (!opened && context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('系统声音设置打不开，请手动前往：系统设置 → 声音')),
                );
              }
            },
            child: const Text('去系统声音设置'),
          ),
        ],
      ),
    );
  }

  /// 自动字幕开关：默认开，进详情/起播自动搜三站字幕挂载，
  /// 关掉只保留播放器菜单手动搜。
  SettingsItem _autoSubtitleItem() => SettingsItem(
    icon: LucideIcons.captions,
    title: '自动字幕',
    subtitle: '进详情自动匹配片名/番号字幕下载挂载，失败静默',
    trailingBuilder: (context) => ValueListenableBuilder<bool>(
      valueListenable: AutoSubtitle.enabled,
      builder: (context, value, _) => SettingsSwitch(
        value: value,
        semanticLabel: '自动字幕',
        onChanged: (v) => unawaited(AutoSubtitle.setEnabled(v)),
      ),
    ),
    onTap: (context, setState) =>
        unawaited(AutoSubtitle.setEnabled(!AutoSubtitle.enabled.value)),
  );

  /// 字幕显示总开关（默认开）：播放器内字幕设置同款，关=三核都
  /// 不自动挂字幕、字幕层不渲染；已关过的用户读盘为关不强改。
  SettingsItem _subtitleVisibleItem() => SettingsItem(
    icon: LucideIcons.captions,
    title: '字幕显示',
    subtitle: '播放器默认显示字幕，关掉后不自动挂字幕',
    trailingBuilder: (context) => ValueListenableBuilder<bool>(
      valueListenable: PlayerMenuPreferences.subtitleVisible,
      builder: (context, value, _) => SettingsSwitch(
        value: value,
        semanticLabel: '字幕显示',
        onChanged: (v) =>
            unawaited(PlayerMenuPreferences.setSubtitleVisible(v)),
      ),
    ),
    onTap: (context, setState) => unawaited(
      PlayerMenuPreferences.setSubtitleVisible(
        !PlayerMenuPreferences.subtitleVisible.value,
      ),
    ),
  );

  /// 18 成人内容开关：默认关闭，关=成人站点/短剧成人档/演员库/
  /// 搜索推荐成人条目全部隐藏；开=恢复显示。切换即时生效。
  SettingsItem _adultContentItem() => SettingsItem(
    icon: LucideIcons.shield_alert,
    title: '18 成人内容',
    subtitle: '关闭时隐藏成人站点、短剧成人档与演员库',
    trailingBuilder: (context) => ValueListenableBuilder<bool>(
      valueListenable: MidnightGate.activated,
      builder: (context, value, _) => SettingsSwitch(
        value: value,
        semanticLabel: '18 成人内容',
        onChanged: (v) => unawaited(MidnightGate.setEnabled(v)),
      ),
    ),
    onTap: (context, setState) =>
        unawaited(MidnightGate.setEnabled(!MidnightGate.activated.value)),
  );

  /// 内容过滤（2026-12-09 用户令）：关键词/番号前缀/女优黑名单、
  /// 最短时长、已看隐藏、弱化模式，进管理页编辑名单。
  SettingsItem _contentFilterItem() => SettingsItem(
    icon: LucideIcons.ban,
    title: '内容过滤',
    subtitle: '关键词/番号前缀/女优黑名单、最短时长、已看隐藏',
    onTap: (context, _) => Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const ContentFilterPage()),
    ),
  );

  /// OLED 纯黑：画布纯黑省电，卡片 / 弹层保持近黑，靠描边撑住层次。
  /// 只在深色外观下显示（浅色 / 墨水屏没有可省的黑）。
  SettingsItem _oledModeItem() => SettingsItem(
    icon: LucideIcons.smartphone,
    title: 'OLED 纯黑',
    subtitle: '大面积纯黑省电，仅在深色外观下生效',
    trailingBuilder: (context) => ValueListenableBuilder<bool>(
      valueListenable: oledModeNotifier,
      builder: (context, value, _) => SettingsSwitch(
        value: value,
        semanticLabel: 'OLED 纯黑',
        onChanged: (v) => unawaited(_setOledMode(context, v)),
      ),
    ),
    onTap: (context, setState) {
      unawaited(_setOledMode(context, !oledModeNotifier.value));
    },
  );

  Future<void> _setOledMode(BuildContext context, bool value) async {
    oledModeNotifier.value = value;
    try {
      final sp = await SharedPreferences.getInstance();
      if (!await sp.setBool(oledModeKey, value)) {
        throw StateError('OLED preference was not saved');
      }
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('OLED 纯黑已更新，但未能保存')));
      }
    }
  }

  /// 背景主题：预设色（按当前亮度过滤）或自定义图片，全应用生效，首页
  /// 也跟着换；墨水屏下不生效（纯黑白是硬件约束）。
  SettingsItem _backgroundItem() => SettingsItem(
    icon: LucideIcons.image,
    title: '背景主题',
    subtitle: '全应用背景色或图片，首页也生效',
    trailingBuilder: (context) => ValueListenableBuilder<AppBackground>(
      valueListenable: backgroundNotifier,
      builder: (context, bg, _) {
        if (bg.isImage) return const Icon(LucideIcons.image);
        final color = bg.presetColor;
        if (color != null) {
          return Container(
            width: 24,
            height: 24,
            decoration: BoxDecoration(
              color: color,
              shape: BoxShape.circle,
              border: Border.all(color: moyiDarkCardBorder),
            ),
          );
        }
        return const Text('默认');
      },
    ),
    onTap: (context, setState) {
      unawaited(_pickBackground(context));
    },
  );

  /// 背景动效开关：七彩琉璃流光动画，关了退静态渐变（省电）。
  SettingsItem _backgroundAnimationItem() => SettingsItem(
    icon: LucideIcons.sparkles,
    title: '背景动效',
    subtitle: '七彩琉璃流光动画，关了用静态渐变',
    trailingBuilder: (context) => ValueListenableBuilder<bool>(
      valueListenable: backgroundAnimationNotifier,
      builder: (context, value, _) => Switch(
        value: value,
        onChanged: (v) => unawaited(_setBackgroundAnimation(context, v)),
      ),
    ),
    onTap: (context, setState) {
      unawaited(
        _setBackgroundAnimation(context, !backgroundAnimationNotifier.value),
      );
    },
  );

  Future<void> _setBackgroundAnimation(BuildContext context, bool value) async {
    backgroundAnimationNotifier.value = value;
    try {
      final sp = await SharedPreferences.getInstance();
      if (!await sp.setBool(backgroundAnimationKey, value)) {
        throw StateError('Background animation preference was not saved');
      }
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('背景动效已更新，但未能保存')));
      }
    }
  }

  Future<void> _pickBackground(BuildContext context) async {
    final isDark = isDarkAppearance(
      systemBrightness: MediaQuery.platformBrightnessOf(context),
    );
    final presets = [
      for (final preset in backgroundPresets)
        // 整套色板（紫红 / 中国红）不按亮度过滤：浅色外观下选了也整套
        // 切深色字面，字体不会被底色吞掉。
        if (preset.dark == isDark || preset.palette != null) preset,
    ];
    final pick = await showDialog<String>(
      context: context,
      builder: (context) => XpAlertDialog(
        title: const Text('背景主题'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(LucideIcons.ban),
                title: const Text('默认'),
                subtitle: const Text('跟随主题画布'),
                onTap: () => Navigator.pop(context, 'default'),
              ),
              for (final preset in presets)
                ListTile(
                  leading: Container(
                    width: 24,
                    height: 24,
                    decoration: BoxDecoration(
                      color: preset.color,
                      shape: BoxShape.circle,
                    ),
                  ),
                  title: Text(preset.name),
                  subtitle: preset.palette != null
                      ? const Text('整套主题 · 弹窗跟着换色')
                      : null,
                  onTap: () => Navigator.pop(context, preset.id),
                ),
              ListTile(
                leading: const Icon(LucideIcons.image),
                title: const Text('从相册选图'),
                onTap: () => Navigator.pop(context, 'custom'),
              ),
            ],
          ),
        ),
      ),
    );
    if (pick == null || !context.mounted) return;
    await _applyBackgroundPick(context, pick);
  }

  Future<void> _applyBackgroundPick(BuildContext context, String pick) async {
    String? imagePath;
    if (pick == 'custom') {
      // 选图器本身可能起不来（权限被拒/容器无相册桥）：单独套 try，
      // 失败给明确提示，不让异常从点击处理里裸奔出去（B3 核查补）。
      XFile? file;
      try {
        file = await ImagePicker().pickImage(source: ImageSource.gallery);
      } catch (e) {
        if (context.mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text('选图失败：$e')));
        }
        return;
      }
      if (file == null) return;
      try {
        final docs = await getApplicationDocumentsDirectory();
        final ext = file.path.split('.').last.toLowerCase();
        final safeExt = ['jpg', 'jpeg', 'png', 'webp'].contains(ext)
            ? ext
            : 'jpg';
        final dest = File('${docs.path}/app_background.$safeExt');
        await File(file.path).copy(dest.path);
        imagePath = dest.path;
      } catch (_) {
        if (context.mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('图片保存失败，背景未改')));
        }
        return;
      }
    }
    final bg = AppBackground.decode(
      pick == 'custom' ? 'custom' : pick,
      imagePath,
    );
    backgroundNotifier.value = bg;
    try {
      final sp = await SharedPreferences.getInstance();
      final idSaved = await sp.setString(backgroundKey, bg.id);
      final imageSaved = bg.isImage
          ? await sp.setString(backgroundImageKey, bg.imagePath!)
          : await sp.remove(backgroundImageKey);
      if (!idSaved || !imageSaved) {
        throw StateError('Background preference was not saved');
      }
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('背景已更新，但未能保存')));
      }
    }
  }

  // ── 阅读 ──────────────────────────────────────────────────────────────

  /// 默认关＝现有行为（先进详情页）。听书/短剧与加载失败时仍停留在详情页。
  ///
  /// 书架的「我的书」和发现入口分成两条（issue #103）：书架里的书点开多半是
  /// 接着读，首页/搜索里的书往往还要先看简介，一条全局开关会让两边互相干扰。
  SettingsItem _shelfDirectReaderItem() => SettingsItem(
    icon: LucideIcons.book_open,
    title: '书架点书直接进入阅读',
    subtitle: '在书架、阅读历史里点书时跳过详情页，接着上次进度读',
    trailingBuilder: (context) => ValueListenableBuilder<bool>(
      valueListenable: BookOpenPreferences.instance.shelfDirectReader,
      builder: (context, value, _) => SettingsSwitch(
        value: value,
        semanticLabel: '书架点书直接进入阅读',
        onChanged: (v) =>
            unawaited(BookOpenPreferences.instance.setShelfDirectReader(v)),
      ),
    ),
    onTap: (context, setState) {
      final current = BookOpenPreferences.instance.shelfDirectReader.value;
      unawaited(BookOpenPreferences.instance.setShelfDirectReader(!current));
    },
  );

  SettingsItem _discoverDirectReaderItem() => SettingsItem(
    icon: LucideIcons.search,
    title: '首页与搜索点书直接进入阅读',
    subtitle: '在首页、搜索、榜单、作者页等入口点书时跳过详情页',
    trailingBuilder: (context) => ValueListenableBuilder<bool>(
      valueListenable: BookOpenPreferences.instance.discoverDirectReader,
      builder: (context, value, _) => SettingsSwitch(
        value: value,
        semanticLabel: '首页与搜索点书直接进入阅读',
        onChanged: (v) =>
            unawaited(BookOpenPreferences.instance.setDiscoverDirectReader(v)),
      ),
    ),
    onTap: (context, setState) {
      final current = BookOpenPreferences.instance.discoverDirectReader.value;
      unawaited(BookOpenPreferences.instance.setDiscoverDirectReader(!current));
    },
  );
  // ── 听书 ──────────────────────────────────────────────────────────────

  SettingsItem _backgroundAudioItem() => SettingsItem(
    icon: LucideIcons.radio,
    title: '后台听书与保活',
    subtitle: '强制常开：切到后台或锁屏黑屏继续播放不杀进程，通知栏常驻控制卡片',
    trailingBuilder: (context) => ValueListenableBuilder<bool>(
      valueListenable: AudioPreferences.instance.backgroundPlayback,
      builder: (context, value, _) => SettingsSwitch(
        value: value,
        semanticLabel: '后台听书与保活',
        onChanged: (v) =>
            unawaited(AudioPreferences.instance.setBackgroundPlayback(v)),
      ),
    ),
    onTap: (context, setState) {
      final current = AudioPreferences.instance.backgroundPlayback.value;
      unawaited(AudioPreferences.instance.setBackgroundPlayback(!current));
    },
  );

  /// 切后台且听书在播时在桌面显示灵动岛胶囊（封面 + 标题 + 播放/暂停
  /// + 关闭），点胶囊回听书页，回前台自动收起；悬浮窗权限拿不到时
  /// 只有通知栏控制。开启流程照抄视频悬浮窗开关：无权限先打开系统
  /// 设置让用户授予，授予后回来再点一次。
  SettingsItem _audioCapsuleItem() => SettingsItem(
    icon: LucideIcons.audio_lines,
    title: '后台灵动岛胶囊',
    subtitle: '切到后台且听书在播时在桌面显示悬浮胶囊，需要悬浮窗权限',
    trailingBuilder: (context) => ValueListenableBuilder<bool>(
      valueListenable: AudioPreferences.instance.audioCapsule,
      builder: (context, value, _) => SettingsSwitch(
        value: value,
        semanticLabel: '后台灵动岛胶囊',
        onChanged: (enabled) => unawaited(_setAudioCapsule(context, enabled)),
      ),
    ),
    onTap: (context, setState) {
      final current = AudioPreferences.instance.audioCapsule.value;
      unawaited(_setAudioCapsule(context, !current));
    },
  );

  Future<void> _setAudioCapsule(BuildContext context, bool enabled) async {
    if (!enabled) {
      await AudioPreferences.instance.setAudioCapsule(false);
      return;
    }
    if (await NativePlayer.canDrawOverlays()) {
      await AudioPreferences.instance.setAudioCapsule(true);
      return;
    }
    await NativePlayer.requestOverlayPermission();
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请在系统设置中允许“显示在其他应用的上层”，然后回来再开启')),
      );
    }
  }

  /// 听书倍速的变速实现（issue #129）：默认交给系统混音器，高倍速下明显
  /// 没那么「电音」；内建 Sonic 作为厂商实现异常时的回退档。
  ///
  /// 与「视频解码器」同理：audio sink 在 build 时定型，新建播放器才生效。
  SettingsItem _audioRateEngineItem() => SettingsItem(
    icon: LucideIcons.gauge,
    title: '听书变速引擎',
    subtitle: '高倍速发毛、像电音时可在两档间切换，重新进入听书页生效',
    trailingBuilder: (context) => ValueListenableBuilder<AudioRateEngine>(
      valueListenable: AudioPreferences.instance.rateEngine,
      builder: (context, value, _) {
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              value.label,
              style: TextStyle(fontSize: 13, color: moyiMutedOnDark),
            ),
            const SizedBox(width: 4),
            Icon(LucideIcons.chevron_right, size: 18, color: moyiMutedOnDark),
          ],
        );
      },
    ),
    onTap: (context, setState) => _showAudioRateEngineDialog(context, setState),
  );

  Future<void> _showAudioRateEngineDialog(
    BuildContext context,
    StateSetter refresh,
  ) async {
    final current = AudioPreferences.instance.rateEngine.value;
    final selected = await showDialog<AudioRateEngine>(
      context: context,
      builder: (c) => XpSimpleDialog(
        backgroundColor: moyiSheetFillNow,
        title: const Text('听书变速引擎'),
        children: [
          RadioGroup<AudioRateEngine>(
            groupValue: current,
            onChanged: (v) {
              if (v != null) Navigator.pop(c, v);
            },
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final value in AudioRateEngine.values)
                  RadioListTile<AudioRateEngine>(
                    value: value,
                    title: Text(
                      value.label,
                      style: const TextStyle(color: Colors.white),
                    ),
                    subtitle: Text(switch (value) {
                      AudioRateEngine.wsola =>
                        '与番茄官方同一套算法（FFmpeg atempo），高倍速听感最接近原声',
                      AudioRateEngine.platform => '系统混音器变速，不依赖本应用的 native 库',
                      AudioRateEngine.builtIn =>
                        'Media3 内建 Sonic，最稳（默认，1.0.121 的行为）',
                    }, style: TextStyle(color: moyiMutedOnDark)),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
    if (selected == null || !context.mounted) return;
    await AudioPreferences.instance.setRateEngine(selected);
    refresh(() {});
  }

  // ── 短剧 ──────────────────────────────────────────────────────────────

  // ── 数据 ──────────────────────────────────────────────────────────────

  SettingsItem _clearHistItem() => SettingsItem(
    icon: LucideIcons.trash,
    title: '清空历史',
    subtitle: '删除全部阅读/播放历史与累计时长',
    onTap: (context, setState) => _confirmClear(
      context,
      '清空历史',
      '确定清空全部阅读/播放历史与累计时长吗？',
      LibraryStore.instance.clearReadingData,
    ),
  );

  // ── 站源：站点健康学习（魔蚁同步批 A3）────────────────────────

  /// 总开关（默认开）：按搜索 / 详情 / 播放成功率学习站点健康度，
  /// 供搜索调度与选站弹窗状态点使用；关时不打点不排序。
  SettingsItem _siteHealthEnabledItem() => SettingsItem(
    icon: LucideIcons.activity,
    title: '站点健康排序',
    subtitle: '按搜索 / 详情 / 播放成功率优先调度健康站',
    trailingBuilder: (context) => ValueListenableBuilder<bool>(
      valueListenable: SiteHealthPrefs.instance.enabled,
      builder: (context, value, _) => SettingsSwitch(
        value: value,
        semanticLabel: '站点健康排序',
        onChanged: (v) => unawaited(SiteHealthPrefs.instance.setEnabled(v)),
      ),
    ),
    onTap: (context, setState) {
      final current = SiteHealthPrefs.instance.enabled.value;
      unawaited(SiteHealthPrefs.instance.setEnabled(!current));
    },
  );

  /// 选站弹窗按健康排序（默认关）：开了弹窗里组内站点按健康分
  /// 降序；默认关保持登记表里的站点顺序。
  SettingsItem _siteHealthPickerSortItem() => SettingsItem(
    icon: LucideIcons.arrow_down_wide_narrow,
    title: '选站弹窗按健康排序',
    subtitle: '切换站点时把更稳的站排前面，默认关',
    trailingBuilder: (context) => ValueListenableBuilder<bool>(
      valueListenable: SiteHealthPrefs.instance.pickerSort,
      builder: (context, value, _) => SettingsSwitch(
        value: value,
        semanticLabel: '选站弹窗按健康排序',
        onChanged: (v) => unawaited(SiteHealthPrefs.instance.setPickerSort(v)),
      ),
    ),
    onTap: (context, setState) {
      final current = SiteHealthPrefs.instance.pickerSort.value;
      unawaited(SiteHealthPrefs.instance.setPickerSort(!current));
    },
  );

  /// 清空健康记录：删掉已学习的成败计数，全部站回到未知。
  SettingsItem _siteHealthClearItem() => SettingsItem(
    icon: LucideIcons.trash,
    title: '清空健康记录',
    subtitle: '删除已学习的站点成败记录，全部站回到未知',
    onTap: (context, setState) => _confirmClear(
      context,
      '清空健康记录',
      '将删除已学习的站点成败记录，全部站回到未知状态。',
      () => SiteHealthStore.instance.clear(),
    ),
  );

  Future<void> _confirmClear(
    BuildContext context,
    String title,
    String message,
    Future<void> Function() action,
  ) async {
    final ok = await showSettingsConfirmDialog(
      context: context,
      title: title,
      message: message,
      confirmLabel: '清空',
      destructive: true,
    );
    if (!ok || !context.mounted) return;
    try {
      await action();
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('已清空')));
      }
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('清空失败，请重试')));
      }
    }
  }
}

/// 主题模式的可选项：三种深浅色模式 + 墨水屏。墨水屏本不是 ThemeMode，
/// 但用户眼里它就是第四种外观，所以放进同一个选择器（同 legado）。
enum _AppearanceChoice {
  system('跟随系统'),
  light('浅色'),
  dark('深色'),
  eink('墨水屏');

  const _AppearanceChoice(this.label);

  final String label;
}
