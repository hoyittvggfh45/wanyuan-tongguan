import 'package:flutter/widgets.dart';

import '../../services/reader_preferences.dart';

/// Resolve display policy without rewriting the user's saved animation.
///
/// 用户显式选择的翻页方式（仿真/覆盖/平移）照常生效：系统的无障碍浏览、
/// 关闭动画、减弱动态效果只影响菜单/浮层等装饰性动效，不再降级正文翻页
/// （上游 8011f719+6885e16b）。只有墨水屏模式（全局或墨水屏纸色）与
/// “点击立即翻页”保持零动画。本地翻页门控原本就只有墨水屏/立即翻页
/// （eink_reading.dart），本文件补上游的统一判定与降级原因文案供设置页用。
ReaderPageTurnStyle effectiveReaderTurnStyle(
  BuildContext context, {
  required ReaderPageTurnStyle style,
  bool eink = false,
  bool instantSwipe = false,
}) => eink || instantSwipe ? ReaderPageTurnStyle.none : style;

/// Explains why a non-instant saved [style] is currently downgraded to a hard
/// cut, so settings UIs do not silently ignore the user's choice.
///
/// 仅墨水屏模式会停用翻页动效；系统动效偏好不会降级显式选择的翻页方式。
String? readerTurnMotionSuppressionReason(
  BuildContext context, {
  required ReaderPageTurnStyle style,
  bool globalEink = false,
  bool einkPreset = false,
  bool instantSwipe = false,
}) {
  if (instantSwipe || style == ReaderPageTurnStyle.none) return null;
  if (globalEink) {
    return '全局墨水屏模式已开启，翻页动效已强制停用';
  }
  if (einkPreset) {
    return '当前使用墨水屏纸色，翻页动效已停用，切换其他纸色即可恢复';
  }
  return null;
}
