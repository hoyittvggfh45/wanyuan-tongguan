/// 榜单每日随机（2026-12-20 用户令「榜单能不能每日随机更换」）：
/// 以本地日期为种子对候选池做确定性洗牌——同日多次打开/刷新
/// 顺序稳定不变，次日种子变、顺序与入榜成员自动更换；不落盘、
/// 不联网，各页签用不同 [salt] 互不雷同。
library;

/// 日期种子：年月日拼整数（本地时区，跨零点自动换榜）。
int dailyRankingSeed(DateTime day) =>
    day.year * 10000 + day.month * 100 + day.day;

/// 确定性哈希（FNV-1a 64 位 + splitmix 收尾），同输入恒同输出，
/// 不依赖平台随机数，保证同日稳定。
int _dailyHash(String text) {
  var hash = 0xcbf29ce484222325;
  for (final unit in text.codeUnits) {
    hash ^= unit;
    hash = (hash * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
  }
  hash ^= hash >> 33;
  hash = (hash * 0xff51afd7ed558ccd) & 0xFFFFFFFFFFFFFFFF;
  hash ^= hash >> 33;
  return hash;
}

/// 按当日种子洗牌 [items]（纯函数）：每条以 [keyOf] 取稳定键，
/// 按 hash(种子|salt|键) 排序；输入顺序不同结果也一致，
/// 同日稳定、次日换序。原列表不被修改。
List<T> dailyShuffled<T>(
  List<T> items, {
  required String Function(T item) keyOf,
  required String salt,
  DateTime? day,
}) {
  final seed = dailyRankingSeed(day ?? DateTime.now());
  final decorated =
      [
        for (final item in items)
          (item: item, rank: _dailyHash('$seed|$salt|${keyOf(item)}')),
      ]..sort((a, b) {
        final byRank = a.rank.compareTo(b.rank);
        if (byRank != 0) return byRank;
        return keyOf(a.item).compareTo(keyOf(b.item));
      });
  return [for (final entry in decorated) entry.item];
}
