import 'package:flutter/material.dart';

import 'home_design.dart';

/// The card stream's tail (`aes.xml` + `widget/u4.java`, footer type 199).
///
/// Three states, all 12sp [HomePalette.muted]:
/// loading「加载中...」/ retry「加载失败，点击重试」(tap reloads) /
/// done「已显示全部内容」— the done form sits between two 12×0.5dp rules
/// with 8dp top / 32dp bottom padding; the others take 16dp top / 24dp
/// bottom (`vu`)。
///
/// 重试整行可点且触控高度不小于 44dp；[includeBottomSafeArea] 为 true 时
/// 底部再加上系统手势条安全区（直接铺在页面底部的列表用它）。
class HomeStreamFooter extends StatelessWidget {
  const HomeStreamFooter.loading({
    super.key,
    this.onRetry,
    this.includeBottomSafeArea = false,
  }) : message = null,
       _state = _StreamFooterState.loading;

  const HomeStreamFooter.retry({
    super.key,
    required this.onRetry,
    this.includeBottomSafeArea = false,
    this.message,
  }) : _state = _StreamFooterState.retry;

  const HomeStreamFooter.done({
    super.key,
    this.onRetry,
    this.includeBottomSafeArea = false,
  }) : message = null,
       _state = _StreamFooterState.done;

  final _StreamFooterState _state;
  final VoidCallback? onRetry;
  final bool includeBottomSafeArea;

  /// 翻页失败原因（已映射成用户文案）：流尾明示，不只报
  /// 「加载失败」让用户猜是网络还是站方故障。
  final String? message;

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    final color = palette.muted;
    final safeBottom = includeBottomSafeArea
        ? MediaQuery.paddingOf(context).bottom
        : 0.0;
    switch (_state) {
      case _StreamFooterState.done:
        return Padding(
          padding: EdgeInsets.only(top: 8, bottom: 32 + safeBottom),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(width: 12, height: 0.5, color: color),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Text(
                  '已显示全部内容',
                  style: TextStyle(fontSize: 12, height: 1.2, color: color),
                ),
              ),
              Container(width: 12, height: 0.5, color: color),
            ],
          ),
        );
      case _StreamFooterState.retry:
        return Padding(
          padding: EdgeInsets.only(top: 16, bottom: 24 + safeBottom),
          child: GestureDetector(
            onTap: onRetry,
            behavior: HitTestBehavior.opaque,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 44),
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      '加载失败，点击重试',
                      style: TextStyle(fontSize: 12, height: 1.2, color: color),
                    ),
                    if (message != null && message!.trim().isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          message!,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 11,
                            height: 1.2,
                            color: color,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
      case _StreamFooterState.loading:
        return Padding(
          padding: EdgeInsets.only(top: 16, bottom: 24 + safeBottom),
          child: Center(
            child: Text(
              '加载中...',
              style: TextStyle(fontSize: 12, height: 1.2, color: color),
            ),
          ),
        );
    }
  }
}

enum _StreamFooterState { loading, retry, done }
