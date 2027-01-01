import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_lucide/flutter_lucide.dart';

import '../services/backend_service.dart';
import '../services/fixad_m3u8.dart';
import '../services/lan_share_preferences.dart';
import '../services/local_media_proxy.dart';
import '../services/local_proxy_preferences.dart';
import '../services/net_resilience.dart';
import '../widgets/home/home_design.dart';
import '../widgets/series_detail/moyi_detail_theme.dart';
import '../widgets/settings/settings_widgets.dart';
import 'log_viewer_page.dart';

/// Local API service console.
///
/// The backend exposes a read-only HTTP API on loopback so external readers
/// (Legado book sources, local tooling) can consume it. There is no built-in
/// Web UI any more: this page is the only place the interface is described.
///
/// Deliberately short. Three things matter here — is it running, what address
/// do I paste elsewhere, and let me check that address actually answers. The
/// endpoint list is a reference, so it stays collapsed until asked for.
class ApiServicePage extends StatefulWidget {
  const ApiServicePage({super.key});

  @override
  State<ApiServicePage> createState() => _ApiServicePageState();
}

class _ApiServicePageState extends State<ApiServicePage> {
  String _status = '';
  bool _checking = false;
  bool _switching = false;
  bool _lanShare = false;
  bool _showEndpoints = false;

  /// 本地代理（FongMiTV 同款）：开关、端口、运行状态。开关默认开
  /// （FongMiTV 常驻无开关，等价默认开）；关掉会停掉监听、正在播的
  /// 代理流断一次，蜘蛛与播放器退回直连或报「本地代理已关闭」。
  String _proxyStatus = '';
  int? _proxyPort;
  bool _proxyEnabled = true;
  bool _proxySwitching = false;
  bool _proxyChecking = false;

  /// Result of the manual local-proxy connectivity check, null when never run.
  String? _proxyProbeResult;
  bool _proxyProbeOk = false;

  /// 网络容灾两开关（GitHub 镜像回退 / DNS over HTTPS），都默认开。
  bool _mirrorEnabled = true;
  bool _dohEnabled = true;

  /// 智能去广告（FIXAD）开关的页面态：与播放器菜单写同一个 Pref
  /// （m3u8FixAd，默认开），进页加载落盘值。
  bool _fixAdEnabled = false;
  int _fixAdStrength = 1;

  /// Device-pool size reported by `/health`; null until the first answer.
  int? _devices;

  /// Result of the manual connectivity check, null when never run.
  String? _probeResult;
  bool _probeOk = false;

  /// LAN addresses of this device, most likely WiFi first. Empty while sharing
  /// is off or the lookup failed.
  List<String> _lanAddresses = const [];

  @override
  void initState() {
    super.initState();
    _loadShareState();
    _refresh();
    _loadProxyState();
    _loadNetResilienceState();
    _loadFixAdState();
  }

  Future<void> _loadFixAdState() async {
    await FixAdPreference.load();
    if (!mounted) return;
    setState(() {
      _fixAdEnabled = FixAdPreference.enabledListenable.value;
      _fixAdStrength = FixAdPreference.strengthListenable.value;
    });
  }

  Future<void> _toggleFixAd(bool value) async {
    await FixAdPreference.setEnabled(value);
    if (!mounted) return;
    setState(() => _fixAdEnabled = value);
  }

  Future<void> _setFixAdStrength(int value) async {
    await FixAdPreference.setStrength(value);
    if (!mounted) return;
    setState(() => _fixAdStrength = value);
  }

  Future<void> _loadNetResilienceState() async {
    await NetResiliencePreferences.instance.load();
    if (!mounted) return;
    setState(() {
      _mirrorEnabled =
          NetResiliencePreferences.instance.githubMirrorEnabled.value;
      _dohEnabled = NetResiliencePreferences.instance.dohEnabled.value;
    });
  }

  Future<void> _toggleGithubMirror(bool value) async {
    await NetResiliencePreferences.instance.setGithubMirrorEnabled(value);
    if (!mounted) return;
    setState(() => _mirrorEnabled = value);
  }

  Future<void> _toggleDoh(bool value) async {
    await NetResiliencePreferences.instance.setDohEnabled(value);
    if (!mounted) return;
    setState(() => _dohEnabled = value);
  }

  Future<void> _loadProxyState() async {
    await LocalProxyPreferences.instance.load();
    _refreshProxyState();
  }

  /// 只读内存里的服务状态：不发请求、不起服务，进页即显示。
  void _refreshProxyState() {
    if (!mounted) return;
    final proxy = LocalMediaProxy.instance;
    setState(() {
      _proxyEnabled = LocalProxyPreferences.instance.enabled.value;
      _proxyStatus = proxy.isRunning ? '运行中' : '已停止';
      _proxyPort = proxy.port;
    });
  }

  /// Explicit self-test for the local proxy: GET / must answer
  /// `local-proxy-ok`. Reports what the client actually got back.
  Future<void> _probeProxy() async {
    if (_proxyChecking) return;
    setState(() => _proxyChecking = true);
    String result;
    var ok = false;
    final base = LocalMediaProxy.instance.baseUrl;
    if (base.isEmpty) {
      result = '未运行 · 先打开本地代理开关';
    } else {
      final client = HttpClient();
      try {
        final request = await client
            .getUrl(Uri.parse('$base/'))
            .timeout(const Duration(seconds: 3));
        final response = await request.close().timeout(
          const Duration(seconds: 3),
        );
        final body = await response.transform(utf8.decoder).join();
        ok = response.statusCode == 200 && body.contains('local-proxy-ok');
        result = ok
            ? '通了 · HTTP 200 · 本地代理在听'
            : '返回 HTTP ${response.statusCode}';
      } catch (error) {
        result = '不通 · $error';
      } finally {
        client.close();
      }
    }
    if (!mounted) return;
    setState(() {
      _proxyProbeOk = ok;
      _proxyProbeResult = result;
      _proxyChecking = false;
    });
    _refreshProxyState();
  }

  Future<void> _toggleLocalProxy(bool value) async {
    if (_proxySwitching) return;
    if (!value) {
      final confirmed = await showSettingsConfirmDialog(
        context: context,
        title: '关闭本地代理',
        message:
            '蜘蛛与播放器将不再走本地代理取数/取流，部分站点的封面与播放'
            '会走直连或报错，正在播的代理流会中断一次。\n\n'
            'FongMiTV 的本地代理是常驻的，这里默认也是开着的。',
        confirmLabel: '关闭',
      );
      if (!confirmed) return;
    }
    if (!mounted) return;
    setState(() => _proxySwitching = true);
    await LocalProxyPreferences.instance.setEnabled(value);
    try {
      if (value) {
        await LocalMediaProxy.instance.start();
      } else {
        await LocalMediaProxy.instance.stop();
      }
    } catch (_) {
      // The status row below reports it after the refresh.
    }
    if (!mounted) return;
    setState(() => _proxySwitching = false);
    _refreshProxyState();
  }

  Future<void> _loadShareState() async {
    await LanSharePreferences.instance.load();
    final enabled = LanSharePreferences.instance.enabled.value;
    final addresses = enabled ? await _detectLanAddresses() : const <String>[];
    if (!mounted) return;
    setState(() {
      _lanShare = enabled;
      _lanAddresses = addresses;
    });
  }

  /// IPv4 addresses of up-link interfaces.
  ///
  /// `NetworkInterface.list` enumerates every interface, including loopback and
  /// (on Android) cellular/tunnel ones. Only usable LAN addresses are useful to
  /// show, so link-local and loopback are filtered out and the result is
  /// ordered with private ranges first.
  static Future<List<String>> _detectLanAddresses() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
        includeLinkLocal: false,
      );
      final found = <String>[];
      for (final interface in interfaces) {
        for (final address in interface.addresses) {
          if (!address.isLoopback) found.add(address.address);
        }
      }
      found.sort((a, b) {
        int rank(String ip) => ip.startsWith('192.168.')
            ? 0
            : ip.startsWith('10.')
            ? 1
            : ip.startsWith('172.')
            ? 2
            : 3;
        return rank(a).compareTo(rank(b));
      });
      return found;
    } catch (_) {
      return const [];
    }
  }

  String get _base {
    final base = BackendService.instance.baseUrl;
    return base.endsWith('/') ? base.substring(0, base.length - 1) : base;
  }

  /// Port the core is bound to, taken from [baseUrl] so the LAN rows and the
  /// loopback row cannot disagree.
  String get _listenPort {
    final parts = Uri.tryParse(_base);
    if (parts == null || parts.port == 0) return '';
    return '${parts.port}';
  }

  /// Reads `/health` once and keeps both the verdict and the device count.
  ///
  /// The count is the only real signal `/health` carries, so showing「运行中」
  /// alone threw it away. It does not touch upstream or the device pool's
  /// rotating budget, which is why the probe uses it instead of a search.
  Future<void> _refresh() async {
    if (_checking) return;
    setState(() => _checking = true);
    int? devices;
    var ok = false;
    try {
      final base = BackendService.instance.baseUrl;
      final response = await BackendService.instance.transport.send(
        'GET',
        Uri.parse('$base/health'),
        timeout: const Duration(seconds: 3),
      );
      if (response.statusCode == 200) {
        ok = true;
        try {
          final decoded = jsonDecode(utf8.decode(response.body));
          if (decoded is Map && decoded['devices'] is num) {
            devices = (decoded['devices'] as num).toInt();
          }
        } catch (_) {
          // A body we cannot parse still proves the listener answered.
        }
      }
    } catch (_) {
      ok = false;
    }
    if (!mounted) return;
    setState(() {
      _status = ok ? '运行中' : '已停止';
      _devices = devices;
      _checking = false;
    });
  }

  /// Explicit self-test: reports what the client actually got back.
  ///
  /// [refresh] keeps the row's own state quiet; this one is a deliberate action
  /// so it is allowed to say "通了 / 不通" out loud.
  Future<void> _probe() async {
    if (_checking) return;
    setState(() => _checking = true);
    String result;
    var ok = false;
    try {
      final base = BackendService.instance.baseUrl;
      final response = await BackendService.instance.transport.send(
        'GET',
        Uri.parse('$base/health'),
        timeout: const Duration(seconds: 5),
      );
      ok = response.statusCode == 200;
      result = ok ? '通了 · HTTP 200' : '返回 HTTP ${response.statusCode}';
      if (ok) {
        try {
          final decoded = jsonDecode(utf8.decode(response.body));
          if (decoded is Map && decoded['devices'] is num) {
            result =
                '通了 · HTTP 200 · ${(decoded['devices'] as num).toInt()} 个设备';
          }
        } catch (_) {}
      }
    } catch (error) {
      result = '不通 · $error';
    }
    if (!mounted) return;
    setState(() {
      _probeOk = ok;
      _probeResult = result;
      _checking = false;
    });
    await _refresh();
  }

  Future<void> _toggleLanShare(bool value) async {
    if (_switching) return;
    if (value) {
      final confirmed = await showSettingsConfirmDialog(
        context: context,
        title: '开启局域网共享',
        message:
            '同一网络下的其他设备将能访问这些接口，无需密码。\n\n'
            '开启后本地服务会重启，正在进行的请求会中断一次。',
        confirmLabel: '开启',
      );
      if (!confirmed) return;
    }
    if (!mounted) return;
    setState(() => _switching = true);
    await LanSharePreferences.instance.setEnabled(value);
    try {
      await BackendService.instance.restartForListenMode();
    } catch (_) {
      // The status row below reports it after the refresh.
    }
    final addresses = value ? await _detectLanAddresses() : const <String>[];
    if (!mounted) return;
    setState(() {
      _lanShare = value;
      _lanAddresses = addresses;
      _switching = false;
    });
    await _refresh();
  }

  Future<void> _copy(String label, String value) async {
    if (value.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: value));
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('已复制$label')));
  }

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    final theme = Theme.of(context);
    final healthy = _status == '运行中';
    // 相对路径：根地址已经在上面的卡片里，这里再拼一遍只会让列表更难读。
    const endpoints = <(String, String, String)>[
      ('搜索', '/api/v1/search/fanqie?query=', '替换为关键词'),
      ('详情', '/api/v1/books/{book_id}', '书名、作者、简介、封面'),
      ('目录', '/api/v1/books/{book_id}/directory', '章节列表'),
      ('正文', '/api/v1/chapters/{item_id}', '章节正文与插图'),
    ];

    return SettingsScaffold(
      title: '本地接口',
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        children: [
          // 状态：一行说完「跑没跑 + 几个设备 + 要不要再测一次」。
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
            child: Row(
              children: [
                Container(
                  key: const ValueKey('api-status-dot'),
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    // 运行中的状态点跟随主题强调色：墨水屏退化为纯黑。
                    color: healthy ? moyiGold : moyiMutedOnDark,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  _devices == null ? _status : '$_status · $_devices 个设备',
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: Colors.white,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const Spacer(),
                TextButton.icon(
                  onPressed: _checking ? null : _probe,
                  icon: _checking
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(LucideIcons.activity, size: 16),
                  label: const Text('自测'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    foregroundColor: moyiMutedOnDark,
                  ),
                ),
              ],
            ),
          ),
          if (_probeResult != null)
            Padding(
              padding: const EdgeInsets.only(left: 20, bottom: 8),
              child: Text(
                _probeResult!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: _probeOk ? moyiGold : Colors.white,
                ),
              ),
            ),

          // 地址 + 局域网开关：两者都是「怎么访问」，合成一块。
          _card(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _addressRow(
                  palette: palette,
                  theme: theme,
                  label: _lanShare ? '本机' : '地址',
                  value: _base,
                ),
                Divider(height: 20, color: moyiDarkCardBorder),
                InkWell(
                  onTap: _switching ? null : () => _toggleLanShare(!_lanShare),
                  borderRadius: BorderRadius.circular(8),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Row(
                      children: [
                        Icon(
                          _lanShare ? LucideIcons.wifi : LucideIcons.wifi_off,
                          size: 16,
                          color: moyiMutedOnDark,
                        ),
                        const SizedBox(width: 8),
                        Text(
                          '局域网共享',
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: Colors.white,
                          ),
                        ),
                        const Spacer(),
                        if (_switching)
                          const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        else
                          SettingsSwitch(
                            value: _lanShare,
                            semanticLabel: '局域网共享',
                            onChanged: _switching ? null : _toggleLanShare,
                          ),
                      ],
                    ),
                  ),
                ),
                if (_lanShare) ...[
                  if (_lanAddresses.isEmpty)
                    Text(
                      '未检测到局域网地址，请确认已连接 WiFi。',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: moyiMutedOnDark,
                      ),
                    )
                  else
                    for (final ip in _lanAddresses)
                      _addressRow(
                        palette: palette,
                        theme: theme,
                        label: '局域网',
                        value: 'http://$ip:$_listenPort',
                      ),
                  const SizedBox(height: 4),
                  Text(
                    '无密码，同一网络下任何设备都能读取。公共 WiFi 建议关闭。',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: Colors.white,
                    ),
                  ),
                ],
              ],
            ),
          ),

          const SizedBox(height: 8),
          // 本地代理（FongMiTV 同款）：开关、端口、运行状态、地址、自测。
          // 蜘蛛与播放器走它取数/取流：/r/ 直取转发（带头、HLS 改写）、
          // /h/ 蜘蛛 localProxy 会话、/proxy 兼容 FongMiTV 的
          // 127.0.0.1:9978/proxy 地址（jar 蜘蛛的封面、danai 的加密图）。
          _card(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      key: const ValueKey('local-proxy-status-dot'),
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(
                        color: _proxyStatus == '运行中'
                            ? moyiGold
                            : moyiMutedOnDark,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '本地代理',
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: Colors.white,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      _proxyPort == null
                          ? _proxyStatus
                          : '$_proxyStatus · 端口 $_proxyPort',
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: Colors.white,
                      ),
                    ),
                    const Spacer(),
                    TextButton.icon(
                      onPressed: _proxyChecking ? null : _probeProxy,
                      icon: _proxyChecking
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(LucideIcons.activity, size: 16),
                      label: const Text('自测'),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        foregroundColor: moyiMutedOnDark,
                      ),
                    ),
                  ],
                ),
                if (_proxyProbeResult != null)
                  Padding(
                    padding: const EdgeInsets.only(left: 20, bottom: 4),
                    child: Text(
                      _proxyProbeResult!,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: _proxyProbeOk ? moyiGold : Colors.white,
                      ),
                    ),
                  ),
                Divider(height: 20, color: moyiDarkCardBorder),
                _addressRow(
                  palette: palette,
                  theme: theme,
                  label: '地址',
                  value: LocalMediaProxy.instance.baseUrl,
                  emptyText: '已关闭',
                ),
                Divider(height: 20, color: moyiDarkCardBorder),
                InkWell(
                  onTap: _proxySwitching
                      ? null
                      : () => _toggleLocalProxy(!_proxyEnabled),
                  borderRadius: BorderRadius.circular(8),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Row(
                      children: [
                        Icon(
                          _proxyEnabled
                              ? LucideIcons.globe
                              : LucideIcons.globe_off,
                          size: 16,
                          color: moyiMutedOnDark,
                        ),
                        const SizedBox(width: 8),
                        Text(
                          '本地代理开关',
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: Colors.white,
                          ),
                        ),
                        const Spacer(),
                        if (_proxySwitching)
                          const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        else
                          SettingsSwitch(
                            value: _proxyEnabled,
                            semanticLabel: '本地代理开关',
                            onChanged: _proxySwitching
                                ? null
                                : _toggleLocalProxy,
                          ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 4),
                // 智能去广告（FIXAD）：清洗走本机代理的 /fixad 路由，
                // 故代理关时置灰（DS 侧同口径：QJS 不可用置灰）。
                Opacity(
                  opacity: _proxyEnabled ? 1 : 0.45,
                  child: _netSwitchRow(
                    theme: theme,
                    icon: Icons.auto_fix_high_outlined,
                    label: '智能去广告',
                    value: _fixAdEnabled,
                    onChanged: _proxyEnabled
                        ? (value) => unawaited(_toggleFixAd(value))
                        : (_) {},
                  ),
                ),
                // 鲸落式智能去广告强度：保守只删广告标记段，标准
                // 五级全跑，强力放宽阈值；误杀先降档再关总开关。
                Opacity(
                  opacity: _proxyEnabled && _fixAdEnabled ? 1 : 0.45,
                  child: Row(
                    children: [
                      const Text('去广告强度'),
                      const SizedBox(width: 12),
                      for (final (value, label) in const [
                        (0, '保守'),
                        (1, '标准'),
                        (2, '强力'),
                      ])
                        Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: ChoiceChip(
                            label: Text(label),
                            selected: _fixAdStrength == value,
                            onSelected: _proxyEnabled && _fixAdEnabled
                                ? (_) => unawaited(_setFixAdStrength(value))
                                : null,
                          ),
                        ),
                    ],
                  ),
                ),
                Text(
                  '经本地代理清洗 m3u8 点播清单，整段删贴片/插片广告，需本地代理开启；清洗失败自动回原清单播放。开启后弹幕时间轴可能错位。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: moyiMutedOnDark,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  'FongMiTV 同款：蜘蛛包出的 127.0.0.1:9978/proxy 地址由本服务接住，/r/ 带头转发、/h/ 走蜘蛛 localProxy。关掉后部分站点封面与播放会走直连或报错。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: moyiMutedOnDark,
                  ),
                ),
              ],
            ),
          ),

          const SizedBox(height: 8),
          // 网络容灾：GitHub 镜像回退 + DNS over HTTPS，两开关默认开。
          _card(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(LucideIcons.shield, size: 16, color: moyiMutedOnDark),
                    const SizedBox(width: 8),
                    Text(
                      '网络容灾',
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: Colors.white,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                _netSwitchRow(
                  theme: theme,
                  icon: LucideIcons.git_branch,
                  label: 'GitHub 镜像回退',
                  value: _mirrorEnabled,
                  onChanged: _toggleGithubMirror,
                ),
                Text(
                  '插件索引、插件包、订阅文件这些放在 GitHub 上的文件拉不到时，自动改走 jsDelivr 镜像重拉。默认开。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: moyiMutedOnDark,
                  ),
                ),
                Divider(height: 20, color: moyiDarkCardBorder),
                _netSwitchRow(
                  theme: theme,
                  icon: LucideIcons.lock,
                  label: '加密 DNS（DoH）',
                  value: _dohEnabled,
                  onChanged: _toggleDoh,
                ),
                Text(
                  '域名解析失败或被污染时，改走 Cloudflare / Google 的加密 DNS 解析再连接，证书仍按原域名校验。默认开。番茄核心、播放器取流与网页内核的解析不在此列。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: moyiMutedOnDark,
                  ),
                ),
              ],
            ),
          ),

          // 接口是参考信息，默认收起；要用的人自己点开。
          const SizedBox(height: 8),
          TextButton.icon(
            onPressed: () => setState(() => _showEndpoints = !_showEndpoints),
            icon: Icon(
              _showEndpoints
                  ? LucideIcons.chevron_down
                  : LucideIcons.chevron_right,
              size: 16,
              color: moyiMutedOnDark,
            ),
            label: Text(
              _showEndpoints ? '隐藏接口' : '查看可用接口',
              style: TextStyle(color: moyiMutedOnDark),
            ),
            style: TextButton.styleFrom(
              alignment: Alignment.centerLeft,
              visualDensity: VisualDensity.compact,
            ),
          ),
          if (_showEndpoints)
            _card(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (var i = 0; i < endpoints.length; i++) ...[
                    if (i > 0) Divider(height: 18, color: moyiDarkCardBorder),
                    _endpointRow(
                      palette: palette,
                      theme: theme,
                      name: endpoints[i].$1,
                      path: endpoints[i].$2,
                      hint: endpoints[i].$3,
                    ),
                  ],
                  const SizedBox(height: 10),
                  Text(
                    '路径拼在上面的地址后面；{ } 内是变量，需替换成实际 ID。',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: moyiMutedOnDark,
                    ),
                  ),
                ],
              ),
            ),

          const SizedBox(height: 8),
          _card(
            child: InkWell(
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const LogViewerPage()),
              ),
              borderRadius: BorderRadius.circular(8),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Row(
                  children: [
                    Icon(
                      LucideIcons.terminal,
                      size: 18,
                      color: moyiMutedOnDark,
                    ),
                    const SizedBox(width: 10),
                    Text(
                      '运行日志',
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: Colors.white,
                      ),
                    ),
                    const Spacer(),
                    Icon(
                      LucideIcons.chevron_right,
                      size: 16,
                      color: moyiMutedOnDark,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _card({required Widget child}) => SettingsGroupCard(
    showDividers: false,
    children: [Padding(padding: const EdgeInsets.all(16), child: child)],
  );

  /// One copyable address line: label, address, copy affordance.
  Widget _addressRow({
    required HomePalette palette,
    required ThemeData theme,
    required String label,
    required String value,
    String emptyText = '等待服务启动',
  }) {
    return InkWell(
      onTap: value.isEmpty ? null : () => _copy('地址', value),
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          children: [
            SizedBox(
              width: 44,
              child: Text(
                label,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: moyiMutedOnDark,
                ),
              ),
            ),
            Expanded(
              child: Text(
                value.isEmpty ? emptyText : value,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: Colors.white,
                  fontFamily: 'monospace',
                ),
              ),
            ),
            Icon(LucideIcons.copy, size: 15, color: moyiMutedOnDark),
          ],
        ),
      ),
    );
  }

  /// 网络容灾卡里的一行开关：图标 + 名称 + 开关，整行可点。
  Widget _netSwitchRow({
    required ThemeData theme,
    required IconData icon,
    required String label,
    required bool value,
    required ValueChanged<bool> onChanged,
  }) {
    return InkWell(
      onTap: () => onChanged(!value),
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          children: [
            Icon(icon, size: 16, color: moyiMutedOnDark),
            const SizedBox(width: 8),
            Text(
              label,
              style: theme.textTheme.bodyMedium?.copyWith(color: Colors.white),
            ),
            const Spacer(),
            SettingsSwitch(
              value: value,
              semanticLabel: label,
              onChanged: onChanged,
            ),
          ],
        ),
      ),
    );
  }

  /// One endpoint: name, relative path, one-line purpose.
  Widget _endpointRow({
    required HomePalette palette,
    required ThemeData theme,
    required String name,
    required String path,
    required String hint,
  }) {
    return InkWell(
      onTap: () => _copy(name, '$_base$path'),
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text(
                  name,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: Colors.white,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 5,
                    vertical: 1,
                  ),
                  decoration: BoxDecoration(
                    color: moyiDarkCardFill,
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Text(
                    'GET',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: moyiMutedOnDark,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 2),
            Text(
              path,
              style: theme.textTheme.bodySmall?.copyWith(
                color: Colors.white,
                fontFamily: 'monospace',
              ),
            ),
            Text(
              hint,
              style: theme.textTheme.bodySmall?.copyWith(
                color: moyiMutedOnDark,
                fontSize: 11,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
