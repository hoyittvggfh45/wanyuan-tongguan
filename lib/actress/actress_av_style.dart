import 'package:flutter/material.dart';

import '../widgets/cover_preview.dart';
import '../widgets/series_detail/moyi_detail_theme.dart';
import 'actress_magnet_enrich.dart';
import 'actress_models.dart';

/// 演员库模块样式：版式照 AvPlay（2026-11-26 用户发四张真
/// 机截图 + 反编译源码规格表 UI_SPEC.md 定版：选中页签粗
/// 体 + 底部色线；选中胶囊色底；作品卡番号强调色、徽标
/// （有资源绿字 / 字幕橙字 / 高清蓝字）、日期次字；演员卡
/// 方形圆角照片 + 名字居中加粗；间距梯队：页边距 16、区
/// 块距 20、条目间距 10；圆角梯队 4/8/12/16）。
///
/// 配色 2026-12-01 用户令改走 App 同款魔蚁深紫蓝主题：原
/// AvPlay 浅色值（白底 #FFFFFF 等）与 App 其余页面深色底
/// 不一致，整套令牌改指 lib/widgets/series_detail/
/// moyi_detail_theme.dart 的现成常量，不新发明色值：底 =
/// moyiSheetFillNow（实色深紫，页面渐变底由 MoyiPageBackground
/// 另行铺）、卡面/输入填充 = moyiSheetCardFill / moyiDark-
/// CardFill（深底上的白 18%）、正文 = 纯白（魔蚁口径标题
/// 白字）、次字 = moyiMutedOnDark、描边 = moyiDarkCard-
/// Border、强调 = moyiPink、选中胶囊底 = moyiSheetCardFill
/// （与频道页未选胶囊同为白 alpha 填充，选中靠强调色字 +
/// 边区分）。绿 / 橙 / 蓝是徽标语义色（有资源 / 字幕 /
/// 高清与来源角标），不是背景面，本次不动。
abstract final class AvStyle {
  static Color get bg => moyiSheetFillNow;
  static Color get softBg => moyiDarkCardFill;
  static Color get fieldFill => moyiSheetCardFill;
  static Color get text => moyiInkNow;
  static Color get dim => moyiMutedOnDark;
  static Color get warm => moyiBodyOnDark;
  static Color get accent => moyiPink;
  static Color get accentSoft => moyiSheetCardFill;
  static Color get border => moyiDarkCardBorder;
  static const green = Color(0xFF55B16C);
  static const orange = Color(0xFFF08C00);
  static const blue = Color(0xFF2B91AF);
}

/// 胶囊（源切换 / 分类 / 标签共用）：选中 = 白 alpha 底 +
/// 强调粉字，未选 = 实色深紫底 + 白 alpha 边 + 白字
/// （配色口径见 [AvStyle] 头注）。
class AvPill extends StatelessWidget {
  const AvPill({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.compact = false,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(999),
      child: Container(
        padding: EdgeInsets.symmetric(
          horizontal: compact ? 10 : 14,
          vertical: compact ? 4 : 7,
        ),
        decoration: BoxDecoration(
          color: selected ? AvStyle.accentSoft : AvStyle.bg,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: selected ? AvStyle.accentSoft : AvStyle.border,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: selected ? AvStyle.accent : AvStyle.text,
            fontSize: compact ? 12 : 13,
            fontWeight: selected ? FontWeight.w700 : FontWeight.w400,
          ),
        ),
      ),
    );
  }
}

/// 页签式文字（演员列表分类行，照 AvPlay 页签版式）：选中 =
/// 强调粉粗体 + 底部 2px 粉线，未选 = 次字色。
class AvTabText extends StatelessWidget {
  const AvTabText({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.fromLTRB(2, 6, 2, 5),
        decoration: BoxDecoration(
          border: Border(
            bottom: BorderSide(
              color: selected ? AvStyle.accent : Colors.transparent,
              width: 2.5,
            ),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: selected ? AvStyle.accent : AvStyle.dim,
            fontSize: 14.5,
            fontWeight: selected ? FontWeight.w700 : FontWeight.w400,
          ),
        ),
      ),
    );
  }
}

/// 作品来源角标（合并演员页分清数据来源用，2026-11-28 用户
/// 令「两个合并数据来源分开」）：压在封面右上角的实色小胶
/// 囊。本地库＝绿、JavDB＝蓝，与两边页面同一套摆法，用户一
/// 眼能分清每部作品是哪边来的。
class ActressSourceBadge extends StatelessWidget {
  const ActressSourceBadge.local({super.key})
    : label = '本地库',
      color = AvStyle.green;

  const ActressSourceBadge.javdb({super.key})
    : label = 'JavDB',
      color = AvStyle.blue;

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: const TextStyle(
          color: Colors.white,
          fontSize: 10,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}

/// 作品卡（三屏共用，照 AvPlay 列表项摆法）：竖版封面圆角
/// 在上，其下标题一行截断、番号酒红 + 徽标行、日期灰字。
/// 评分我们没有数据，不编。徽标只在数据支持时传：
/// [hasResource] = 库里有地址（绿字「有资源」），
/// [hasSubtitle] = 分类/标签带字幕（橙字「字幕」）。
class AvWorkCard extends StatelessWidget {
  const AvWorkCard({
    super.key,
    required this.cover,
    required this.title,
    required this.code,
    required this.date,
    required this.onTap,
    this.sourceLabel = '',
    this.actress = '',
    this.hasResource = false,
    this.hasSubtitle = false,
    this.hasHd = false,
    this.duration = '',
    this.busy = false,
    this.topRight,
    this.previewResolver,
    this.previewId = '',
  });

  final String cover;
  final String title;
  final String code;
  final String date;
  final VoidCallback onTap;

  /// 站点来源（标题下番号行尾，2026-12-21 用户令）：在线卡
  /// 标在线那个站点名，本地数据库卡标库里 play_from 的站点
  /// （黄色仓库/8k影库等，多来源连显）；空不显、不编造。
  final String sourceLabel;

  /// 关联女优名（2026-12-21 用户令标签/番号/女优都要关
  /// 联）：番号行下与日期同行显示（女优 · 日期），不另加
  /// 行高免网格溢出；空不显、不编造。
  final String actress;
  final bool hasResource;
  final bool hasSubtitle;

  /// 高清徽标（规格表证实 AvPlay 徽标文案有「高清」，数据来
  /// 自 hd 字段；我们按分类/标签含高清口径映射）。
  final bool hasHd;

  /// 时长徽标（压在封面右下，在线源用）。
  final String duration;

  /// 取流中遮罩（在线源点卡后）。
  final bool busy;

  /// 封面右上角小控件（本地卡的收藏星）。
  final Widget? topRight;

  /// 封面自动预览片头（传了才播，全局并发协调）。
  final CoverPreviewResolver? previewResolver;
  final String previewId;

  @override
  Widget build(BuildContext context) {
    // 磁力哈希串永不露名（2026-11-29 铁律）：番号栏位是哈
    // 希就改显标题里提出来的真番号（提不出就当没有番号），
    // 占位框与番号标签都不许印哈希；标题按真标题→真番号
    // →占位清洗。
    final displayCode = magnetCardDisplayCode(rawCode: code, title: title);
    final displayTitle = magnetSafeDisplayTitle(title, displayCode);
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: AspectRatio(
              aspectRatio: 3 / 4,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Container(
                    color: AvStyle.softBg,
                    child: cover.isEmpty
                        ? Center(
                            child: Text(
                              displayCode.isEmpty ? 'NV' : displayCode,
                              style: TextStyle(
                                color: AvStyle.dim,
                                fontSize: 11,
                              ),
                            ),
                          )
                        : Image.network(
                            cover,
                            fit: BoxFit.cover,
                            // 格宽 ≤140dp：按格宽解码，旧实现全尺寸
                            // 解码原图，演员库列表滚动解码卡顿+占内存。
                            cacheWidth:
                                (160 * MediaQuery.devicePixelRatioOf(context))
                                    .ceil(),
                            gaplessPlayback: true,
                            errorBuilder: (_, _, _) => const SizedBox.shrink(),
                          ),
                  ),
                  if (previewResolver != null)
                    CoverPreviewLayer(
                      previewId: previewId,
                      resolve: previewResolver!,
                    ),
                  if (duration.isNotEmpty)
                    Positioned(
                      right: 4,
                      bottom: 4,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 5,
                          vertical: 1,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xB3000000),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          duration,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 10,
                          ),
                        ),
                      ),
                    ),
                  if (topRight != null)
                    Positioned(right: 2, top: 2, child: topRight!),
                  if (busy)
                    const Positioned.fill(
                      child: ColoredBox(
                        color: Color(0x66000000),
                        child: Center(
                          child: SizedBox(
                            width: 22,
                            height: 22,
                            child: CircularProgressIndicator(
                              strokeWidth: 2.5,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            displayTitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: AvStyle.text,
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 2),
          Row(
            children: [
              Flexible(
                child: Text(
                  displayCode,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: AvStyle.accent,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (hasResource) ...[
                const SizedBox(width: 6),
                const Text(
                  '有资源',
                  style: TextStyle(color: AvStyle.green, fontSize: 11),
                ),
              ],
              if (hasSubtitle) ...[
                const SizedBox(width: 6),
                const Text(
                  '字幕',
                  style: TextStyle(color: AvStyle.orange, fontSize: 11),
                ),
              ],
              if (hasHd) ...[
                const SizedBox(width: 6),
                const Text(
                  '高清',
                  style: TextStyle(color: AvStyle.blue, fontSize: 11),
                ),
              ],
              if (sourceLabel.trim().isNotEmpty) ...[
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    sourceLabel.trim(),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: AvStyle.blue,
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 2),
          Text(
            [
              if (actress.trim().isNotEmpty) actress.trim(),
              if (date.trim().isNotEmpty) date.trim(),
            ].join(' · '),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: actress.trim().isNotEmpty ? AvStyle.text : AvStyle.dim,
              fontSize: 11,
            ),
          ),
        ],
      ),
    );
  }
}

/// 作品网格布局（三屏共用）：三列竖版卡。格比按实测留
/// 余量（390 宽下格高比内容高多约 6px，防字体度量差溢出）。
const avWorkGridDelegate = SliverGridDelegateWithMaxCrossAxisExtent(
  maxCrossAxisExtent: 140,
  mainAxisSpacing: 10,
  crossAxisSpacing: 10,
  childAspectRatio: 0.53,
);
