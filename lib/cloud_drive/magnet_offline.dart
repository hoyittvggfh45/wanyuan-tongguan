/// 磁力点按 → 115 离线提交的判定单元（演员库详情页下载链接区用）。
///
/// 只做判定与文案组装，不碰网络、不碰 BuildContext：登录判据与
/// 提交函数都由调用方注入（生产走引擎的 pan115LoggedIn /
/// pan115OfflineClient().submitOffline，测试注入假件）。详情页
/// 拿到结果后自己负责弹提示/弹登录引导/管提交中状态。
library;

import 'cloud_115_offline.dart';
import 'cloud_providers.dart';

/// 一次磁力点按的结果分类。
enum MagnetTapOutcome {
  /// 已提交成功。
  submitted,

  /// 提交失败（结果带可直接上屏的中文原因文案）。
  failed,

  /// 未登录 115：调用方弹「未登录 115 网盘」引导弹窗。
  notLoggedIn,

  /// 已有一次提交在飞：本次点按被防重复点拦下，调用方忽略。
  busy,
}

/// 磁力点按结果：分类 + 上屏文案（notLoggedIn/busy 时为空，
/// 文案由调用方按各自口径出）。
class MagnetTapResult {
  const MagnetTapResult(this.outcome, [this.message = '']);

  final MagnetTapOutcome outcome;
  final String message;
}

/// 磁力离线提交器：防重复点（提交在飞时后续点按回 busy、
/// 不重复发请求）也收在这里，页面只需按结果出提示。
class MagnetOfflineSubmitter {
  MagnetOfflineSubmitter({required this.isLoggedIn, required this.submit});

  /// 115 是否已登录（与引擎 pan115LoggedIn 同口径：凭证存储
  /// 里 pan115 的 cookie 非空）。
  final Future<bool> Function() isLoggedIn;

  /// 提交一条磁力到 115 离线下载。
  final Future<Pan115SubmitResult> Function(String url) submit;

  bool _busy = false;

  /// 是否有提交在飞（页面据此给对应条目转圈/禁用）。
  bool get busy => _busy;

  static const successMessage = '已提交到 115 离线下载';
  static const genericFailureMessage = '提交失败，请稍后重试';

  /// 失败文案：异常自带中文信息（CloudDriveException）优先，
  /// 拼成「提交失败：<原因>」；拿不到就用通用兜底，不许静默、
  /// 不把异常原文（可能带请求地址）糊上屏。
  static String failureMessageOf(Object error) {
    if (error is CloudDriveException && error.message.isNotEmpty) {
      return '提交失败：${error.message}';
    }
    return genericFailureMessage;
  }

  Future<MagnetTapResult> tap(String url) async {
    if (_busy) return const MagnetTapResult(MagnetTapOutcome.busy);
    bool loggedIn;
    try {
      loggedIn = await isLoggedIn();
    } catch (_) {
      // 登录判据本身读不出来，按未登录引导处理，不静默。
      loggedIn = false;
    }
    if (!loggedIn) {
      return const MagnetTapResult(MagnetTapOutcome.notLoggedIn);
    }
    _busy = true;
    try {
      final result = await submit(url);
      if (result.ok) {
        return const MagnetTapResult(
          MagnetTapOutcome.submitted,
          successMessage,
        );
      }
      // 接口明确回失败：服务端原话优先，没给才通用兜底。
      return MagnetTapResult(
        MagnetTapOutcome.failed,
        result.message.isEmpty
            ? genericFailureMessage
            : '提交失败：${result.message}',
      );
    } catch (e) {
      return MagnetTapResult(MagnetTapOutcome.failed, failureMessageOf(e));
    } finally {
      _busy = false;
    }
  }
}

/// 磁力 infohash 是否合法形态：40 位十六进制或 32 位
/// base32（A-Z2-7）。样本 D212…346 合法；截断/串位/混入
/// 非法字符的哈希交 115 只会建死任务，提交前先拦。
bool magnetHashIsValid(String hash) =>
    RegExp(r'^[0-9a-fA-F]{40}$').hasMatch(hash) ||
    RegExp(r'^[A-Za-z2-7]{32}$').hasMatch(hash);

/// 磁力 dn 显示名（百分号解码后）；没带 dn 回空。来源站
/// 常见 dn=[javlist.me] 只有站名没番号，115 任务名就只
/// 剩站名，刮削/轮询按名对不上番号（2027-01-01 用户
/// 截图等待任务整排 [javlist.me]）。
String magnetDisplayNameOf(String url) {
  final m = RegExp(r'[?&]dn=([^&]+)').firstMatch(url.trim());
  if (m == null) return '';
  var name = m.group(1)!;
  try {
    name = Uri.decodeQueryComponent(name);
  } catch (_) {}
  return name.trim();
}

/// 磁力 dn 里提到的番号与目标番号对不对版：dn 能提码且
/// 与目标归一键不同 = 串号磁力（搜 A 番号捞回 B 番号的
/// 链），不许提交。dn 提不出码（只有站名/标题）不判串
/// 号——来源按番号检索的链仍可用，提交时 dn 改写成番号
/// 标题对版。
bool magnetDnCodeMismatch(String url, String code) {
  if (code.trim().isEmpty) return false;
  final dn = magnetDisplayNameOf(url);
  if (dn.isEmpty) return false;
  final extracted = pan115ExtractCode(dn);
  if (extracted == null) return false;
  return pan115CodeKeyOf(extracted) != pan115CodeKeyOf(code);
}

/// 磁力 dn 参数编码（2027-01-02 用户截图定根）：源站常给
/// dn=[javlist.me] 这种未编码方括号。= 是参数赋值、正常；
/// 方括号是 URI 保留字符（只许出现在主机 IP 字面量里），
/// 未编码进 query 不合 URI 规范，部分网盘（云下载/PikPak
/// 等）解析器会拒收或截断，任务建出来 0B 下载失败。
/// 修法：只把 dn 值先解码再 encodeURIComponent（方括号变
/// %5B/%5D），xt 哈希大小写、tr 等其余参数逐字保留；
/// dn 本已编码的解码再编码结果不变，幂等。复制/分享/
/// 跳转网盘/离线提交统一走这里，不再把裸方括号交出去。
String sanitizeMagnetLink(String url) {
  final trimmed = url.trim();
  if (!trimmed.toLowerCase().startsWith('magnet:')) return trimmed;
  return trimmed.replaceAllMapped(RegExp(r'([?&]dn=)([^&]*)'), (m) {
    var value = m.group(2)!;
    try {
      value = Uri.decodeQueryComponent(value);
    } catch (_) {}
    return '${m.group(1)}${Uri.encodeComponent(value)}';
  });
}

/// 提交前磁力校验：哈希验真，非法回 null（调用方明示失败
/// 换下一条，不交死任务）；合法磁力 dn 编码后回（见
/// [sanitizeMagnetLink]），其余参数保留源站原样。非磁力
/// 链接原样回。
String? normalizeMagnetForOffline(String url, {String displayName = ''}) {
  final trimmed = url.trim();
  if (!trimmed.toLowerCase().startsWith('magnet:')) return trimmed;
  final hash = pan115InfoHashOf(trimmed);
  if (!magnetHashIsValid(hash)) return null;
  return sanitizeMagnetLink(trimmed);
}

/// ED2K 文件链接解析：`ed2k://|file|<名>|<大小>|<32位哈希>|`
/// 后可带 `h=...|sources,...|` 等扩展段、末尾 `|/`。认不出
/// （名/大小/哈希缺一）回 null，不许把残链假提交。
({String name, int size, String hash})? parseEd2kLink(String url) {
  final m = RegExp(
    r'^ed2k://\|file\|([^|]+)\|(\d+)\|([0-9a-fA-F]{32})\|',
    caseSensitive: false,
  ).firstMatch(url.trim());
  if (m == null) return null;
  var name = m.group(1)!.trim();
  try {
    name = Uri.decodeComponent(name);
  } catch (_) {}
  if (name.isEmpty) return null;
  return (
    name: name,
    size: int.tryParse(m.group(2)!) ?? 0,
    hash: m.group(3)!.toLowerCase(),
  );
}

/// ED2K 链接的哈希（小写）；不是完整 ED2K 文件链接回空。
String ed2kHashOf(String url) => parseEd2kLink(url)?.hash ?? '';

/// ED2K 链接里的文件名（百分号解码后）；认不出回空。
String ed2kFileNameOf(String url) => parseEd2kLink(url)?.name ?? '';

/// 从批量粘贴文本提取离线链接（磁力 + ED2K）：混合文本/
/// 换行/空格分隔都认，尾随标点剥掉，磁力按 btih、ED2K 按
/// 文件哈希去重；纯 40 位十六进制 / 32 位 base32 哈希行转
/// 成磁力链。按文本出现顺序出（纯哈希行排最后）。
List<String> extractOfflineLinks(String text) {
  final found = <({int at, String link})>[];
  final seen = <String>{};
  void add(int at, String link, String key) {
    if (seen.add(key)) found.add((at: at, link: link));
  }

  for (final m in RegExp(
    r'''magnet:\?[^\s<>"'，。；、）】]+''',
    caseSensitive: false,
  ).allMatches(text)) {
    var link = m.group(0)!;
    link = link.replaceFirst(RegExp(r'[.,;:!?]+$'), '');
    final hash = RegExp(
      r'xt=urn:btih:([A-Za-z0-9]+)',
      caseSensitive: false,
    ).firstMatch(link)?.group(1)?.toLowerCase();
    if (hash != null) add(m.start, link, 'bt:$hash');
  }
  for (final m in RegExp(
    r'''ed2k://\|file\|[^|\s<>"']+\|\d+\|[0-9a-fA-F]{32}\|(?:[^|\s<>"']*\|)*/?''',
    caseSensitive: false,
  ).allMatches(text)) {
    var link = m.group(0)!;
    link = link.replaceFirst(RegExp(r'[.,;:!?]+$'), '');
    final hash = ed2kHashOf(link);
    if (hash.isNotEmpty) add(m.start, link, 'ed2k:$hash');
  }
  found.sort((a, b) => a.at - b.at);
  final out = [for (final f in found) f.link];
  for (final line in text.split(RegExp(r'[\s,;，；]+'))) {
    final token = line.trim();
    if (RegExp(r'^[0-9a-fA-F]{40}$').hasMatch(token) ||
        RegExp(r'^[A-Za-z2-7]{32}$').hasMatch(token)) {
      final link = 'magnet:?xt=urn:btih:${token.toUpperCase()}';
      if (seen.add('bt:${token.toLowerCase()}')) out.add(link);
    }
  }
  return out;
}

/// 旧名保留（调用方逐步迁 [extractOfflineLinks]）：现同口径
/// 含 ED2K，不再只认磁力。
List<String> extractMagnetLinks(String text) => extractOfflineLinks(text);

/// 批量提交一条的结果（逐条报成功/失败）。
class MagnetBatchItemResult {
  const MagnetBatchItemResult(this.url, this.ok, this.message);
  final String url;
  final bool ok;
  final String message;
}

/// 逐条顺序提交（115 接口不并行轰），失败不中断其余，
/// [onProgress] 每条完成后回调（已完成数, 总数, 本条结果）。
Future<List<MagnetBatchItemResult>> submitMagnetBatch(
  List<String> urls, {
  required Future<Pan115SubmitResult> Function(String url) submit,
  void Function(int done, int total, MagnetBatchItemResult item)? onProgress,
}) async {
  final results = <MagnetBatchItemResult>[];
  for (final url in urls) {
    MagnetBatchItemResult item;
    try {
      final r = await submit(url);
      item = MagnetBatchItemResult(
        url,
        r.ok,
        r.ok
            ? MagnetOfflineSubmitter.successMessage
            : (r.message.isEmpty
                ? MagnetOfflineSubmitter.genericFailureMessage
                : '提交失败：${r.message}'),
      );
    } catch (e) {
      item = MagnetBatchItemResult(
        url,
        false,
        MagnetOfflineSubmitter.failureMessageOf(e),
      );
    }
    results.add(item);
    onProgress?.call(results.length, urls.length, item);
  }
  return results;
}
