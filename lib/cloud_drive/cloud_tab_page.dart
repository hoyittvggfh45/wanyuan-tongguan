import 'package:flutter/material.dart';

import '../widgets/home/home_scrape_progress_button.dart';
import 'cloud_drive_screen.dart';
import 'cloud_offline_panel.dart';
import 'cloud_multimedia_body.dart';
import 'mp_auto_offline_page.dart';

/// 网盘底部导航页（2026-12-14 用户令）：网盘从首页顶部分类
/// 移到底部导航栏；每个底部页签顶部只显示自己独立分类——
/// 网盘顶部只显网盘分类（多媒体/自动化离线/账号管理），
/// 短剧/影视/小说/漫画/听书等其他分类在此不可见。
class CloudTabPage extends StatefulWidget {
  const CloudTabPage({super.key, this.tabPickerIds = const [], this.onPickTab});

  /// 返回选择页签（实验版）：可选页签序列 + 选中回调；顶部
  /// 黑底返回条已删（用户 2026-12-14 18:33 令，其他区域同
  /// 点播口径），分类行上移贴顶，返回走底栏首槽。正式版恒空。
  final List<String> tabPickerIds;
  final ValueChanged<String>? onPickTab;

  /// 网盘页顶部独立分类（顺序即显示顺序）。
  static const List<String> categories = ['多媒体', '自动化离线', '账号管理'];

  /// 网盘页深色可读主题（2027-01-01 用户真机：背景黑的
  /// 看不见字）：壳背景预设可把画布压黑而主题仍是浅色深
  /// 字，多媒体空态/账号页顶提示全被黑底吞掉。本页恒深
  /// 底＋白字成套，不随壳背景预设漂移；卡片面同步深色，
  /// 账号卡不再白卡压黑底。
  static ThemeData readableTheme(ThemeData base) {
    final scheme = base.colorScheme.copyWith(
      brightness: Brightness.dark,
      surface: const Color(0xFF211D2B),
      onSurface: Colors.white,
      surfaceContainerLowest: const Color(0xFF141218),
      surfaceContainerLow: const Color(0xFF1B1824),
      surfaceContainer: const Color(0xFF211D2B),
      surfaceContainerHigh: const Color(0xFF2A2538),
      surfaceContainerHighest: const Color(0xFF332D45),
      onSurfaceVariant: Colors.white70,
      outline: Colors.white38,
      outlineVariant: Colors.white24,
    );
    return base.copyWith(
      colorScheme: scheme,
      scaffoldBackgroundColor: const Color(0xFF141218),
      cardTheme: base.cardTheme.copyWith(color: scheme.surface),
      textTheme: base.textTheme.apply(
        bodyColor: Colors.white,
        displayColor: Colors.white,
      ),
      iconTheme: base.iconTheme.copyWith(color: Colors.white),
      chipTheme: base.chipTheme.copyWith(
        backgroundColor: scheme.surfaceContainerHigh,
        labelStyle: const TextStyle(color: Colors.white),
      ),
      switchTheme: base.switchTheme.copyWith(
        thumbColor: WidgetStateProperty.all(Colors.white),
      ),
    );
  }

  @override
  State<CloudTabPage> createState() => _CloudTabPageState();
}

class _CloudTabPageState extends State<CloudTabPage> {
  int _index = 0;

  @override
  Widget build(BuildContext context) {
    final base = Theme.of(context);
    return Theme(
      data: CloudTabPage.readableTheme(base),
      child: ColoredBox(
        color: const Color(0xFF141218),
        child: SafeArea(
          bottom: false,
          child: Column(
            children: [
              SizedBox(
                height: 46,
                child: Row(
                  children: [
                    // 网盘头像离线入口（2026-12-14 用户问去哪了）：
                    // 原挂首页网盘档品牌行头像，网盘移底栏后品牌行
                    // 没了、入口跟着丢；迁到网盘页分类行左侧头像，
                    // 点一下弹网盘离线（115/PikPak、磁力粘贴、
                    // 一键全部离线）。
                    Padding(
                      padding: const EdgeInsets.only(left: 12),
                      child: GestureDetector(
                        key: const ValueKey('cloud_avatar_offline'),
                        onTap: () => showPanOfflineDialog(context),
                        child: const CircleAvatar(
                          radius: 16,
                          child: Icon(Icons.person, size: 18),
                        ),
                      ),
                    ),
                    Expanded(
                      child: ListView.separated(
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        itemCount: CloudTabPage.categories.length,
                        separatorBuilder: (_, _) => const SizedBox(width: 20),
                        itemBuilder: (context, i) {
                          final selected = i == _index;
                          return GestureDetector(
                            key: ValueKey('cloud_category_$i'),
                            behavior: HitTestBehavior.opaque,
                            onTap: () => setState(() => _index = i),
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Text(
                                  CloudTabPage.categories[i],
                                  style: TextStyle(
                                    fontSize: selected ? 17 : 15,
                                    fontWeight: selected
                                        ? FontWeight.w700
                                        : FontWeight.w500,
                                    color: selected
                                        ? Colors.white
                                        : Colors.white.withValues(alpha: 0.72),
                                  ),
                                ),
                                const SizedBox(height: 5),
                                Container(
                                  width: 16,
                                  height: 2.5,
                                  decoration: BoxDecoration(
                                    color: selected
                                        ? Theme.of(context).colorScheme.primary
                                        : Colors.transparent,
                                    borderRadius: BorderRadius.circular(2),
                                  ),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                    ),
                    // 刮削旋转圆圈：原挂首页网盘档顶栏，网盘移
                    // 底栏后首页档摘掉、圆圈跟着没了；迁到网盘
                    // 页分类行右侧，刮削时转、停了消失。
                    const Padding(
                      padding: EdgeInsets.only(right: 12),
                      child: HomeScrapeProgressButton(onlyWhenActive: true),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: IndexedStack(
                  index: _index,
                  children: const [
                    CloudMultimediaBody(),
                    MpAutoOfflinePage(),
                    // 账号管理在 Expanded 里有界高度，必须自滚；
                    // embedded 是给外层 sliver 贴合用的禁滚动模式，
                    // 用在这里整页滑不动、下面网盘看不到。
                    CloudDriveBody(),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
