import 'package:flutter/material.dart';

import '../series_detail/moyi_detail_theme.dart';

/// 二级分类与标签筛选统一条（2026-12-27 用户截图令「没有的
/// 就按照图中这样更新」：顶部一级分类行、标签筛选行、排序
/// 行、标题/番号字母行，所有视频区统一）。
///
/// 版式照截图：每行左边一个维度名（分类/标签/排序/标题·
/// 番号），右边横滑胶囊，选中高亮。行序固定一级分类下紧跟
/// 二级分类、标签，再排序、标题/番号（各区喂组时照此序）。
/// 2026-12-27 用户追加：筛选区字体 8 号、间距收紧占高更小，
/// 维度名与胶囊字都 8 号，行距/胶囊内边距全收紧。各区把自己真有的数据
/// 喂进来：站点分类、站方筛选组（标签）、数据库标签都走
/// 同一行组件，不各画各的。排序与字母是壳侧统一维度：
/// 排序只有默认/最新/标题（库里没有下载量，不拿假数据冒
/// 充「最多下载」），字母按标题或番号首字筛。
class SecondaryFilterGroup {
  const SecondaryFilterGroup({
    required this.label,
    required this.options,
    required this.selected,
    required this.onPick,
    this.avatarFor,
  });

  /// 行首维度名（分类/二级分类/标签/排序/标题·番号）。
  final String label;

  /// (value, 显示名) 选项；value 空串约定为「全部/默认」。
  final List<({String value, String name})> options;
  final String selected;
  final ValueChanged<String> onPick;

  /// 选项头像（女优筛选行用）：给了就摆在胶囊左侧。
  final Widget? Function(String value, String name)? avatarFor;
}

/// 排序维度统一选项：默认（站方/库内原序）、最新、标题。
const secondarySortOptions = <({String value, String name})>[
  (value: '', name: '默认'),
  (value: 'latest', name: '最新'),
  (value: 'title', name: '标题'),
];

/// 标题/番号字母维度统一选项：全部、0-9、A-Z。
final secondaryLetterOptions = <({String value, String name})>[
  (value: '', name: '全部'),
  (value: '0-9', name: '0-9'),
  for (var i = 0; i < 26; i++)
    (value: String.fromCharCode(65 + i), name: String.fromCharCode(65 + i)),
];

/// 标题/番号首字是否命中字母筛选：番号优先（截图口径标题/
/// 番号同行），任一首字命中即算；0-9 认数字首字。中文标题
/// 首字不是字母数字时只在「全部」里出现，不硬归类。
bool secondaryLetterMatches({
  required String title,
  String code = '',
  required String letter,
}) {
  if (letter.isEmpty) return true;
  bool hit(String text) {
    final clean = text.trim();
    if (clean.isEmpty) return false;
    final first = clean[0].toUpperCase();
    if (letter == '0-9') {
      final unit = first.codeUnitAt(0);
      return unit >= 48 && unit <= 57;
    }
    return first == letter;
  }

  return hit(code) || hit(title);
}

/// 备注/标题里的日期信号（yyyy-MM-dd、yyyy/MM/dd、yyyyMMdd
/// 前缀）：排序「最新」用，取不到回空串排最后，不编造日期。
String secondaryDateSignal(String remark, String title) {
  final match = RegExp(
    r'(20\d{2})[-/.年]?(\d{1,2})[-/.月]?(\d{1,2})',
  ).firstMatch('$remark $title');
  if (match == null) return '';
  final month = match.group(2)!.padLeft(2, '0');
  final day = match.group(3)!.padLeft(2, '0');
  return '${match.group(1)}$month$day';
}

/// 壳侧统一排序：latest 按日期信号倒序（无日期保持原序接
/// 后）、title 按标题升序；默认原样。稳定排序（同键保原序）。
List<T> secondarySorted<T>(
  List<T> items,
  String sort, {
  required String Function(T) titleOf,
  String Function(T)? remarkOf,
}) {
  if (sort.isEmpty || items.length < 2) return items;
  final indexed = [for (var i = 0; i < items.length; i++) (i, items[i])];
  if (sort == 'title') {
    indexed.sort((a, b) {
      final byTitle = titleOf(a.$2).compareTo(titleOf(b.$2));
      return byTitle != 0 ? byTitle : a.$1.compareTo(b.$1);
    });
  } else if (sort == 'latest') {
    indexed.sort((a, b) {
      final da = secondaryDateSignal(remarkOf?.call(a.$2) ?? '', titleOf(a.$2));
      final db = secondaryDateSignal(remarkOf?.call(b.$2) ?? '', titleOf(b.$2));
      final byDate = db.compareTo(da);
      return byDate != 0 ? byDate : a.$1.compareTo(b.$1);
    });
  } else {
    return items;
  }
  return [for (final entry in indexed) entry.$2];
}

class SecondaryFilterBar extends StatefulWidget {
  const SecondaryFilterBar({
    super.key,
    required this.groups,
    this.padding = const EdgeInsets.fromLTRB(16, 0, 16, 8),
  });

  final List<SecondaryFilterGroup> groups;
  final EdgeInsets padding;

  @override
  State<SecondaryFilterBar> createState() => _SecondaryFilterBarState();
}

class _SecondaryFilterBarState extends State<SecondaryFilterBar> {
  /// 筛选区收起态（2026-12-27 鸿蒙群反馈 154 补丁88 女优库
  /// 筛选行占高、下边内容区很小，问中间能否加收起按钮）：
  /// 只藏行不碰已选——选中值在各区父状态里，收起/展开来回
  /// 切已选不丢；收起时一行摘要摆已选，下边内容区让出来。
  /// 本组件是各区共用条（演员库/点播短剧成人站网格/短剧
  /// 核心/成人档/直播），一处加钮各区同吃，不逐区各画。
  bool _collapsed = false;

  @override
  Widget build(BuildContext context) {
    final visible = [
      for (final group in widget.groups)
        if (group.options.length > 1) group,
    ];
    if (visible.isEmpty) return const SizedBox.shrink();
    // 单行不占高，不摆收起钮；两行起才有收起的意义。
    final collapsible = visible.length >= 2;
    final pickedSummary = [
      for (final group in visible)
        if (group.selected.isNotEmpty)
          '${group.label} ${group.options.where((o) => o.value == group.selected).map((o) => o.name).firstOrNull ?? group.selected}',
    ].join(' · ');
    return Padding(
      padding: widget.padding,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          AnimatedSize(
            duration: const Duration(milliseconds: 180),
            alignment: Alignment.topCenter,
            child: _collapsed && collapsible
                ? Padding(
                    padding: const EdgeInsets.only(bottom: 2),
                    child: Text(
                      pickedSummary.isEmpty ? '筛选已收起' : '已选：$pickedSummary',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 8,
                        fontWeight: FontWeight.w600,
                        color: moyiMutedOnDark,
                      ),
                    ),
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final group in visible)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 2),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.center,
                            children: [
                              SizedBox(
                                width: 42,
                                child: Text(
                                  group.label,
                                  maxLines: 2,
                                  style: TextStyle(
                                    fontSize: 8,
                                    fontWeight: FontWeight.w700,
                                    color: moyiBodyOnDark,
                                  ),
                                ),
                              ),
                              Expanded(
                                child: SingleChildScrollView(
                                  scrollDirection: Axis.horizontal,
                                  child: Row(
                                    children: [
                                      for (final option in group.options)
                                        Padding(
                                          padding: const EdgeInsets.only(
                                            right: 4,
                                          ),
                                          child: ChoiceChip(
                                            key: ValueKey(
                                              'secondary-${group.label}-${option.value}',
                                            ),
                                            avatar: group.avatarFor?.call(
                                              option.value,
                                              option.name,
                                            ),
                                            label: Text(
                                              option.name,
                                              style: const TextStyle(
                                                fontSize: 8,
                                              ),
                                            ),
                                            labelPadding:
                                                const EdgeInsets.symmetric(
                                                  horizontal: 4,
                                                ),
                                            padding: EdgeInsets.zero,
                                            visualDensity:
                                                VisualDensity.compact,
                                            materialTapTargetSize:
                                                MaterialTapTargetSize
                                                    .shrinkWrap,
                                            selected:
                                                group.selected == option.value,
                                            onSelected: (_) =>
                                                group.onPick(option.value),
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
          ),
          if (collapsible)
            Align(
              alignment: Alignment.center,
              child: TextButton.icon(
                key: const ValueKey('secondary-filter-collapse-toggle'),
                onPressed: () => setState(() => _collapsed = !_collapsed),
                icon: Icon(
                  _collapsed
                      ? Icons.keyboard_arrow_down
                      : Icons.keyboard_arrow_up,
                  size: 14,
                ),
                label: Text(
                  _collapsed ? '展开筛选' : '收起筛选',
                  style: const TextStyle(fontSize: 8),
                ),
                style: TextButton.styleFrom(
                  foregroundColor: moyiBodyOnDark,
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  minimumSize: Size.zero,
                ),
              ),
            ),
        ],
      ),
    );
  }
}
