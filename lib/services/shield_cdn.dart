/// MissAV 片源 CDN（surrit.com 及子域）判定与线路排序（纯函数，
/// 数据库层与播放层共用一份口径，免两处各写一份漂移）。
///
/// surrit 按客户端指纹挡非浏览器客户端（2027-01-01 本机四路
/// 实测 requests/curl_cffi 三指纹/cloudscraper 同构全 403
/// CF Attention Required），壳内中继+补头+过盾通道从未真机
/// 验通。库内多线时它只能作备选：who's/8k 等本地线先播，
/// 只有 MissAV 一条时仍播它（降队尾不删线）。
bool isMissavShieldCdnUrl(String url) {
  final host = Uri.tryParse(url.trim())?.host.toLowerCase() ?? '';
  return host == 'surrit.com' || host.endsWith('.surrit.com');
}

/// 稳定分区：非盾线保原序在前，surrit 盾线保原序沉队尾。
/// 单线/全盾线原样返回顺序不变。手动选线与保存线路不走
/// 这里（它们在详情页竞速层单独置顶，本函数只排库内线）。
List<T> shieldCdnLast<T>(List<T> items, String Function(T item) urlOf) {
  if (items.length < 2) return List<T>.of(items);
  final front = <T>[];
  final shield = <T>[];
  for (final item in items) {
    (isMissavShieldCdnUrl(urlOf(item)) ? shield : front).add(item);
  }
  if (shield.isEmpty || front.isEmpty) return List<T>.of(items);
  return [...front, ...shield];
}
