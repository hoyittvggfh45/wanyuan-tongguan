import 'dart:convert';

enum PlayUrlKind { video, novel, pics, audio }

/// 取流回 parse=1 章节/播放页、壳嗅探抽取都没解出时的错误：
/// 把章节页地址与 playerContent 的头带出来，阅读器取章链据此
/// 抓页抽正文/WebView 渲染兜底。旧口径只抛一句「需要壳解析」，
/// 章节页地址随异常一起丢了，阅读器救援只能拿集 id 猜地址：
/// 8k 集 id 是 web:https://…、春色集 id 是相对路径 /play?id=，
/// 都不是裸 http，救援第一步就判死（2026-12-20 用户实测小说区
/// py 小说仍报 Bad state 该集需要壳解析）。其余调用方仍按
/// StateError 看，行为不变。
class ShellParseNeededError extends StateError {
  ShellParseNeededError(this.pageUrl, {this.headers = const {}})
    : super('该集需要壳解析，当前播放合同只支持直链');

  /// playerContent 回的章节/播放页地址（已剥 web: 前缀）。
  final String pageUrl;

  /// playerContent 回的 dict 头（UA/Referer 等），抓页带上。
  final Map<String, String> headers;
}

/// 集 id / 取流地址里的 web: 前缀剥掉（8k 小说集
/// 「开始阅读$web:https://…」形态）：剥完是 http 才算章节页。
String stripWebPlayPrefix(String value) {
  final trimmed = value.trim();
  return trimmed.toLowerCase().startsWith('web:')
      ? trimmed.substring(4).trim()
      : trimmed;
}

class NovelPayload {
  const NovelPayload({required this.title, required this.content});

  final String title;
  final String content;
}

PlayUrlKind classifyPlayUrl(String url) {
  final trimmed = url.trim();
  if (trimmed.startsWith('novel://')) return PlayUrlKind.novel;
  if (trimmed.startsWith('pics://')) return PlayUrlKind.pics;
  if (isAudioUrl(trimmed)) return PlayUrlKind.audio;
  return PlayUrlKind.video;
}

bool isAudioUrl(String url) {
  final path = url.split('?').first.split('#').first.toLowerCase();
  const extensions = ['.mp3', '.m4a', '.aac', '.flac', '.ogg', '.opus', '.wav'];
  return extensions.any(path.endsWith);
}

/// novel:// 载荷解析（py 书源形态全认）：
/// * 标准 `novel://{"title":…,"content":…}`；
/// * URL 编码过的 JSON（蜘蛛 quote() 后拼的）；
/// * content 是段落数组（逐段拼行）或字段名 text/body；
/// * 纯文本正文直接跟在 novel:// 后（无 JSON 包装）。
/// 只有形态像章节 id/地址（短、无空白无中文标点）才抛错，
/// 不把 id 当正文铺出来；正文形态一律解得出。
NovelPayload parseNovelPayload(String url) {
  var raw = url.trim().substring('novel://'.length).trim();
  Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } catch (_) {
    try {
      final unquoted = Uri.decodeComponent(raw);
      if (unquoted != raw) decoded = jsonDecode(unquoted);
    } catch (_) {}
  }
  if (decoded is Map) {
    final map = Map<String, dynamic>.from(decoded);
    final rawContent = map['content'] ?? map['text'] ?? map['body'] ?? '';
    final content = rawContent is List
        ? rawContent.map((part) => '$part').join('\n')
        : '$rawContent';
    return NovelPayload(
      title: '${map['title'] ?? map['name'] ?? ''}',
      content: content,
    );
  }
  if (decoded is String && decoded.trim().isNotEmpty) {
    return NovelPayload(title: '', content: decoded);
  }
  // 纯文本正文：含换行/空白/中文或够长才认；短 id 串不认。
  final looksLikeText =
      raw.contains('\n') ||
      raw.contains(' ') ||
      RegExp(r'[一-鿿]').hasMatch(raw) ||
      raw.length > 40;
  if (looksLikeText) {
    try {
      raw = Uri.decodeComponent(raw);
    } catch (_) {}
    return NovelPayload(title: '', content: raw);
  }
  throw StateError('小说内容不是合法的 JSON 对象');
}

/// pics:// 载荷解析：`&&` 拼接为标准形；py 漫画源也有回
/// JSON 数组串或逗号/换行分隔图址的，一并认。
List<String> parsePicsUrls(String url) {
  var raw = url.trim().substring('pics://'.length).trim();
  if (raw.startsWith('[')) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return [
          for (final part in decoded)
            if ('$part'.trim().isNotEmpty) '$part'.trim(),
        ];
      }
    } catch (_) {}
  }
  try {
    final unquoted = Uri.decodeComponent(raw);
    if (unquoted.contains('://')) raw = unquoted;
  } catch (_) {}
  return raw
      .split(RegExp(r'&&|[\r\n]+'))
      .expand((part) => part.split(RegExp(r',(?=https?://)')))
      .map((part) => part.trim())
      .where((part) => part.isNotEmpty)
      .toList();
}

/// 小说章节取正文（书架 / 详情点进来的统一入口）。
///
/// 三种形态都要兜住：
/// * `novel://` 载荷 —— 站点按阅读区约定回的标准形态，直接解；
/// * 裸文本 —— FongMi 式回法把正文直接塞进地址，剥掉标签当正文；
/// * 裸 http(s) —— 只是一条章节页地址，壳里没有规则去解析那一页，
///   回空串由阅读器提示「本章没有正文」，绝不把地址当正文铺出来、
///   也不会抛异常把整本书打不开。
String novelTextOfPlayUrl(String url) {
  final trimmed = url.trim();
  if (trimmed.isEmpty) return '';
  if (trimmed.startsWith('novel://')) {
    try {
      return parseNovelPayload(trimmed).content;
    } catch (_) {
      return '';
    }
  }
  if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
    return '';
  }
  return trimmed
      .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
      .replaceAll(RegExp(r'<[^>]+>'), '')
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&amp;', '&')
      .trim();
}

/// 漫画一集的图址（书架 / 详情点进来的统一入口）。
///
/// `pics://` 载荷按约定拆；裸图址串按 [splitComicImageUrls] 认；其余
/// （章节页地址、空串）回空列表，由看图页显示「这一章没取到图」，
/// 不再抛 `substring` 越界把整个阅读器打挂。
List<String> comicImageUrlsOfPlayUrl(String url) {
  final trimmed = url.trim();
  if (trimmed.isEmpty) return const [];
  if (trimmed.startsWith('pics://')) return parsePicsUrls(trimmed);
  final split = splitComicImageUrls(trimmed);
  if (split != null) return split;
  return const [];
}

/// 明显是视频流的地址（m3u8 / mp4 / flv …）。
///
/// 用来兜「阅读 tab 里的条目其实挂的是影视流」：这种情况按视频走，
/// 不能硬塞进阅读器 / 看图页（塞进去只会黑屏或空白）。
bool looksLikeVideoStreamUrl(String url) {
  final path = url.trim().split('?').first.split('#').first.toLowerCase();
  const extensions = ['.m3u8', '.mp4', '.flv', '.mkv', '.ts', '.mov', '.webm'];
  return extensions.any(path.endsWith);
}

/// 登记表里阅读三区的登记形态（调用方把 ContentType 映射到这里；
/// nonvideo_play 不反向依赖登记表，保持纯函数文件零服务依赖）。
enum RegisteredPlayType { novel, comic, audio }

bool _isBareHttpUrl(String value) =>
    (value.startsWith('http://') || value.startsWith('https://')) &&
    !value.contains(RegExp(r'\s'));

bool _isImageUrl(String value) {
  if (!_isBareHttpUrl(value)) return false;
  final path = value.split('?').first.split('#').first.toLowerCase();
  const extensions = [
    '.jpg',
    '.jpeg',
    '.png',
    '.webp',
    '.gif',
    '.bmp',
    '.avif',
  ];
  return extensions.any(path.endsWith);
}

/// 漫画图址裸拼接拆分：按 `&&`/`#` 拆开后每一段都必须是带图片
/// 扩展名的 http(s) 图址才认；拆不开、混着非图址（比如登记成漫画
/// 却回了 mp4）一律返回 null，维持原判不硬组。
List<String>? splitComicImageUrls(String url) {
  final parts = url
      .split(RegExp(r'&&|#'))
      .map((part) => part.trim())
      .where((part) => part.isNotEmpty)
      .toList();
  if (parts.isEmpty) return null;
  if (!parts.every(_isImageUrl)) return null;
  return parts;
}

/// 按登记内容类型兜底分流：只收拾 [classifyPlayUrl] 判成 video 的
/// 地址——形态已明确的（novel:// / pics:// / 音频扩展名）原判不变，
/// 登记类型为空（核心站/未登记站）也原判不变。只有「登记明明是
/// 阅读三区、产物形态却判不准」的地址才按登记类型改判：
///
/// * novel：纯文本正文（FongMi 式回法把正文直接放在 url 里）包成
///   novel:// 载荷；裸 http(s) 单串（章节页地址）形态与视频地址
///   无法区分、需再抓一跳取正文，本函数不硬抓，维持 video（残留）。
/// * comic：图址裸拼接组 pics://（判定见 [splitComicImageUrls]）。
/// * audio：产物就是音频，不再靠扩展名猜——无扩展名的跳转/接口
///   流地址同走音频（治 legado 音频丢类型信息那一格）。
({PlayUrlKind kind, String url}) adaptPlayKindForEntry(
  String url, {
  required RegisteredPlayType? registeredType,
  String chapterTitle = '',
}) {
  final kind = classifyPlayUrl(url);
  if (kind != PlayUrlKind.video || registeredType == null) {
    return (kind: kind, url: url);
  }
  final trimmed = url.trim();
  switch (registeredType) {
    case RegisteredPlayType.audio:
      return (kind: PlayUrlKind.audio, url: url);
    case RegisteredPlayType.novel:
      if (trimmed.isEmpty || _isBareHttpUrl(trimmed)) {
        return (kind: PlayUrlKind.video, url: url);
      }
      final payload = jsonEncode({'title': chapterTitle, 'content': trimmed});
      return (kind: PlayUrlKind.novel, url: 'novel://$payload');
    case RegisteredPlayType.comic:
      final parts = splitComicImageUrls(trimmed);
      if (parts == null) return (kind: PlayUrlKind.video, url: url);
      return (kind: PlayUrlKind.pics, url: 'pics://${parts.join('&&')}');
  }
}

/// 混合站条目形态判定（12.95 用户实证：站点分类带漫画，漫画条目
/// 「[LINDA] 舞ing(125p)」进了视频详情页暂无剧集）。
///
/// 整站形态判不出时按分类/条目判：分类名是漫画/小说/听书的，
/// 该分类下条目按对应阅读形态走，同站视频分类不受影响；
/// 标题带页数标记（(125p)/125页）是图集条目的强信号。
/// 漫剧/动漫是视频不算漫画；小说改编类标题不误判。
/// 返回 'comic' / 'novel' / 'audio' / null。
String? readingKindForCategoryItem({
  String categoryName = '',
  String itemCategory = '',
  String title = '',
  String remark = '',
}) {
  final category = '$categoryName $itemCategory'.trim();
  final text = '$category $title $remark';
  bool has(String needle) => text.contains(needle);

  // 分类名信号最强，先看分类。
  if (category.contains('漫画') ||
      category.contains('图集') ||
      category.contains('图片') ||
      category.contains('写真') ||
      category.toLowerCase().contains('comic') ||
      category.toLowerCase().contains('manga')) {
    return 'comic';
  }
  if (category.contains('小说') ||
      category.contains('书城') ||
      category.toLowerCase().contains('novel')) {
    return 'novel';
  }
  if (category.contains('听书') ||
      category.contains('有声') ||
      category.contains('音频') ||
      category.toLowerCase().contains('audio')) {
    return 'audio';
  }
  // 条目标记：页数 (125p) / 125页 / 共125张 是图集强信号。
  if (RegExp(r'\(\s*\d+\s*p\s*\)', caseSensitive: false).hasMatch(title) ||
      RegExp(r'\d+\s*(页|张图|张)').hasMatch('$title $remark')) {
    return 'comic';
  }
  if (has('漫画') && !has('漫剧') && !has('动漫')) return 'comic';
  return null;
}

/// 打开条目时阅读形态判定（纯函数）：调用方所在区形态最强
/// （小说区/漫画区/听书区点卡一律进对应阅读详情，混合源也
/// 不例外——2026-12-20 录屏小说区 8k 小说进影视播放器定根：
/// 阅读区网格没传区形态，混合源整站判不出、分类名又没传，
/// 落视频详情）；其次整站登记形态；最后分类/条目标记。
String? readingKindForOpen({
  String preferReadingKind = '',
  String? engineReadingKind,
  String categoryName = '',
  String itemCategory = '',
  String title = '',
  String remark = '',
}) {
  if (preferReadingKind == 'novel' ||
      preferReadingKind == 'comic' ||
      preferReadingKind == 'audio') {
    return preferReadingKind;
  }
  return engineReadingKind ??
      readingKindForCategoryItem(
        categoryName: categoryName,
        itemCategory: itemCategory,
        title: title,
        remark: remark,
      );
}

/// 书架分区声明的打开形态 vs 站方实际返回的形态，谁说话算数。
///
/// [preferred] 是书架 tab（或详情页品类）声明的品类，[detected] 是按第一条
/// 集数的地址形态判出来的。规则：
/// * 没声明，或两者一致 → 用判出来的；
/// * 判出来是视频、而且确实是视频流地址（m3u8/mp4…）→ 按视频走（阅读 tab
///   里混进影视条目时不能把阅读器打开成黑屏）；
/// * 其余 → 按声明走。站点把正文/图集藏在一层 HTML 页面后面时，判出来的
///   是 video，照旧走就会拿视频内核去播一个网页 —— 这正是「书架里的小说 /
///   漫画点开打不开」的老病根。
PlayUrlKind resolveShelfOpenKind({
  required PlayUrlKind? preferred,
  required PlayUrlKind detected,
  required String firstUrl,
}) {
  if (preferred == null || preferred == detected) return detected;
  if (detected == PlayUrlKind.video && looksLikeVideoStreamUrl(firstUrl)) {
    return PlayUrlKind.video;
  }
  return preferred;
}

/// HTML 实体解码（正文抽取用）：命名实体只认常见几个，数字
/// 实体（十进制/十六进制）全认，解不开原样保留。
String decodeHtmlEntities(String text) {
  var out = text
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&apos;', "'")
      .replaceAll('&amp;', '&');
  out = out.replaceAllMapped(RegExp(r'&#(\d+);'), (m) {
    final code = int.tryParse(m.group(1)!);
    return code == null ? m.group(0)! : String.fromCharCode(code);
  });
  out = out.replaceAllMapped(RegExp(r'&#[xX]([0-9a-fA-F]+);'), (m) {
    final code = int.tryParse(m.group(1)!, radix: 16);
    return code == null ? m.group(0)! : String.fromCharCode(code);
  });
  return out;
}

String _stripHtmlToText(String html) {
  var text = html
      .replaceAll(
        RegExp(
          r'<(script|style|head|header|footer|nav|aside|form|noscript|svg)[^>]*>.*?</\1>',
          caseSensitive: false,
          dotAll: true,
        ),
        '\n',
      )
      .replaceAll(RegExp(r'<!--.*?-->', dotAll: true), '\n')
      .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
      .replaceAll(
        RegExp(
          r'</(p|div|li|tr|h[1-6]|section|article)>',
          caseSensitive: false,
        ),
        '\n',
      )
      .replaceAll(RegExp(r'<[^>]+>'), '');
  text = decodeHtmlEntities(text);
  const boilerplate = {
    '上一章',
    '下一章',
    '上一页',
    '下一页',
    '目录',
    '章节目录',
    '返回目录',
    '首页',
    '返回首页',
    '返回',
    '收藏',
    '加入书架',
    '推荐',
    '相关推荐',
    '上一话',
    '下一话',
    '上一集',
    '下一集',
  };
  final lines = <String>[];
  for (final raw in text.split('\n')) {
    final line = raw.replaceAll(RegExp(r'[ \t\u3000]+'), ' ').trim();
    if (line.isEmpty || boilerplate.contains(line)) continue;
    if (lines.isNotEmpty && lines.last == line) continue;
    lines.add(line);
  }
  return lines.join('\n');
}

/// 从章节页 HTML 抽小说正文（py 书源 playerContent 回 parse=1
/// 章节页地址、壳解析口径）：优先正文容器（id/class 带
/// content/chapter/article/novel/book/text 的块），其次 <p>
/// 段落群，最后整页剥标签。抽不到回空串，不把导航菜单当正文
/// 的判定靠调用方长度门槛。
String extractNovelTextFromHtml(String html) {
  if (html.trim().isEmpty) return '';
  // 正文容器：开标签 id/class 命中关键词，取其后到同名闭合的
  // 粗略范围（嵌套 div 靠多取一段再剥标签，宁多勿少）。
  final container = RegExp(
    r'<(div|article|section)[^>]*(?:id|class)\s*=\s*"[^"]*(?:content|chapter|article|novel|book|text)[^"]*"[^>]*>',
    caseSensitive: false,
  ).firstMatch(html);
  if (container != null) {
    final rest = html.substring(container.end);
    // 截到页脚/推荐区标记前，避免把整页尾巴带进来。
    final cut = RegExp(
      r'<(footer|aside)[\s>]|相关推荐|猜你喜欢',
      caseSensitive: false,
    ).firstMatch(rest);
    final slice = cut == null ? rest : rest.substring(0, cut.start);
    final text = _stripHtmlToText(slice);
    if (text.length >= 100) return text;
  }
  final paragraphs = <String>[];
  for (final m in RegExp(
    r'<p[^>]*>(.*?)</p>',
    caseSensitive: false,
    dotAll: true,
  ).allMatches(html)) {
    final text = _stripHtmlToText(m.group(1)!);
    if (text.isNotEmpty) paragraphs.add(text);
  }
  final joined = paragraphs.join('\n');
  if (joined.length >= 100) return joined;
  return _stripHtmlToText(html);
}

/// 从章节页 HTML 抽漫画图址：img 的 src/data-src/data-original/
/// data-lazy-src 全认，相对地址按页面补全，去重保序，logo/icon/
/// 头像类小图剔除。抽不到回空表。
List<String> extractComicImageUrlsFromHtml(String html, String pageUrl) {
  if (html.trim().isEmpty) return const [];
  final base = Uri.tryParse(pageUrl);
  final seen = <String>{};
  final out = <String>[];
  void add(String raw) {
    var url = decodeHtmlEntities(raw.trim());
    if (url.isEmpty || url.startsWith('data:')) return;
    if (url.startsWith('//')) url = 'https:$url';
    if (!url.startsWith('http')) {
      if (base == null) return;
      url = base.resolve(url).toString();
    }
    final lower = url.toLowerCase();
    if (lower.contains('logo') ||
        lower.contains('icon') ||
        lower.contains('avatar') ||
        lower.contains('favicon')) {
      return;
    }
    if (seen.add(url)) out.add(url);
  }

  for (final m in RegExp(
    r'''<img[^>]+(?:data-original|data-src|data-lazy-src|src)\s*=\s*["']([^"']+)["']''',
    caseSensitive: false,
  ).allMatches(html)) {
    add(m.group(1)!);
  }
  return out;
}

/// 抽出的文本像不像小说正文：中文占比过低（base64 混淆页、
/// 英文导航菜单）不认，防把混淆脚本当正文塞阅读器。
bool looksLikeNovelText(String text) {
  if (text.length < 50) return false;
  final han = RegExp(r'[一-鿿]').allMatches(text).length;
  return han / text.length >= 0.15;
}
