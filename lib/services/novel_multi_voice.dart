/// 多人朗读切分：旁白一个音色，引号对话按说话人分配男声/女声。
///
/// 判男女的线索（按可靠度）：对话前后旁白里的称谓（她/小姐/姐姐…
/// 对他/先生/哥哥…）、说话人标签（「林晚说道」「陈默沉声道」里
/// 名字带性别字或已知称谓）、同一说话人全章同声（标签稳定映射，
/// 首次出现男女交替定性别）。全无线索的对话男女交替，不全同声。
enum NovelVoiceRole { narration, male, female }

class NovelVoiceSegment {
  const NovelVoiceSegment(this.text, this.role);
  final String text;
  final NovelVoiceRole role;
}

const _femaleClues = [
  '她',
  '小姐',
  '姑娘',
  '姐姐',
  '妹妹',
  '母亲',
  '妈妈',
  '少女',
  '女人',
  '夫人',
  '公主',
  '阿姨',
  '奶奶',
  '女儿',
  '妻子',
  '老婆',
  '女友',
  '师姐',
  '师妹',
  '王妃',
  '皇后',
  '太太',
  '女士',
  '丫头',
  '小丫头',
  '妇人',
];
const _maleClues = [
  '他',
  '先生',
  '哥哥',
  '弟弟',
  '父亲',
  '爸爸',
  '少年',
  '男人',
  '大叔',
  '公子',
  '王爷',
  '儿子',
  '丈夫',
  '老公',
  '男友',
  '师兄',
  '师弟',
  '皇帝',
  '老爷',
  '小伙子',
  '汉子',
  '老头',
  '大哥',
  '二哥',
  '三哥',
];

/// 说话人标签：名字/称谓 + 说话动词。名字限 1-4 个汉字，
/// 动词表覆盖小说常见写法。
final _speakerPattern = RegExp(
  r'([一-鿿]{1,4}?)(?:低声|沉声|冷冷|淡淡|轻声|笑着|哭着|怒声|厉声|缓缓|'
  r'喃喃|幽幽|咬牙|皱眉|挑眉|点头|摇头|摆手|叹了口气|叹气)?'
  r'(?:说道|说|道|喊道|叫道|笑道|问道|答道|回道|应道|吼道|骂道|'
  r'嘀咕道|嘟囔道|开口道|开口|出声道|出声)',
);

NovelVoiceRole? _clueRole(String context) {
  // 离对话最近的线索说了算：取两类线索最后出现位置比远近。
  var femaleAt = -1;
  var maleAt = -1;
  for (final clue in _femaleClues) {
    final at = context.lastIndexOf(clue);
    if (at > femaleAt) femaleAt = at;
  }
  for (final clue in _maleClues) {
    final at = context.lastIndexOf(clue);
    if (at > maleAt) maleAt = at;
  }
  if (femaleAt < 0 && maleAt < 0) return null;
  return femaleAt > maleAt ? NovelVoiceRole.female : NovelVoiceRole.male;
}

String? _cleanLabel(String? label) {
  if (label == null || label.isEmpty) return null;
  // 「他说/她说」这类代词标签不算名字，交给线索判。
  if (label == '他' || label == '她' || label == '它') return null;
  return label;
}

/// 名字本身带性别字（李四娘/王大哥）直接判。
NovelVoiceRole? _labelNameRole(String? label) {
  if (label == null) return null;
  const femaleChars = '娘姐妹姑嫂婆妃后雪梅兰莲玲娜婷艳萍芳秀英玉琴凤花霞';
  const maleChars = '哥弟叔伯爷父龙虎强刚勇磊军杰涛超平峰山海天';
  var female = 0, male = 0;
  for (final ch in label.split('')) {
    if (femaleChars.contains(ch)) female++;
    if (maleChars.contains(ch)) male++;
  }
  if (female == male) return null;
  return female > male ? NovelVoiceRole.female : NovelVoiceRole.male;
}

/// 前置标签：旁白尾部紧贴对话的那次归属（「林晚说道：」），
/// 太远的归属是上一句对话的，不算。
String? _beforeLabel(String before) {
  String? label;
  for (final match in _speakerPattern.allMatches(before)) {
    if (before.length - match.end <= 6) label = match.group(1);
  }
  return _cleanLabel(label);
}

/// 后置标签：对话后立刻跟的归属（「”他说道。」），只认开头
/// 十来字，免得把下一句的说话人安到这句头上。
String? _afterLabel(String after) {
  final head = after.length > 14 ? after.substring(0, 14) : after;
  final match = RegExp(
    r'^[，。、；：\s]*([一-鿿]{1,4}?)(?:低声|沉声|冷冷|淡淡|轻声|笑着|'
    r'哭着|怒声|厉声|缓缓|喃喃|幽幽)?(?:说道|说|道|喊道|叫道|笑道|'
    r'问道|答道|回道|应道|吼道|骂道|开口道|开口|出声)',
  ).firstMatch(head);
  if (match == null) return null;
  // 「”王大哥喊道：“…」是下一句的前置归属，不是这句的后置归属。
  final rest = head.substring(match.end).trimLeft();
  if (rest.startsWith('：') || rest.startsWith(':')) return null;
  return _cleanLabel(match.group(1));
}

/// 前置线索只看旁白最后一小句（句号后），免得上一段的他/她串话。
NovelVoiceRole? _beforeClue(String before) {
  final cut = before.lastIndexOf(RegExp(r'[。！？\n]'));
  final tail = cut >= 0 ? before.substring(cut + 1) : before;
  return _clueRole(tail);
}

/// 后置线索只看紧贴的归属短语（”她笑道），不看后面的正文。
NovelVoiceRole? _afterClue(String after) {
  final head = after.length > 10 ? after.substring(0, 10) : after;
  final match = RegExp(
    r'^[，。、；：\s]*[一-鿿]{1,4}?(?:说道|说|道|笑道|问道|喊道|开口|出声)',
  ).firstMatch(head);
  if (match == null) return null;
  final rest = head.substring(match.end).trimLeft();
  if (rest.startsWith('：') || rest.startsWith(':')) return null;
  return _clueRole(head.substring(0, match.end));
}

/// 把整章正文切成旁白/男声/女声段。引号认 “…”「…」『…』"…"，
/// 引号内是对话（含引号本身不念），引号外是旁白。
List<NovelVoiceSegment> splitMultiVoiceSegments(String text) {
  final raw = <({String text, bool dialogue, String before, String after})>[];
  const pairs = {'“': '”', '「': '」', '『': '』', '"': '"'};
  var cursor = 0;
  var narrationStart = 0;
  while (cursor < text.length) {
    final open = text[cursor];
    final close = pairs[open];
    if (close == null) {
      cursor++;
      continue;
    }
    final end = text.indexOf(close, cursor + 1);
    if (end < 0) break;
    final dialogue = text.substring(cursor + 1, end).trim();
    if (dialogue.isEmpty) {
      cursor = end + 1;
      continue;
    }
    final before = text.substring(narrationStart, cursor);
    raw.add((text: before, dialogue: false, before: '', after: ''));
    // 对话后紧跟的旁白（「…”他说道。」）是判男女的强线索，
    // 先看后面 24 字，不消费它（仍作旁白念）。
    final afterEnd = (end + 25).clamp(0, text.length);
    raw.add((
      text: dialogue,
      dialogue: true,
      before: before.length > 40
          ? before.substring(before.length - 40)
          : before,
      after: text.substring(end + 1, afterEnd),
    ));
    cursor = end + 1;
    narrationStart = cursor;
  }
  raw.add((
    text: text.substring(narrationStart),
    dialogue: false,
    before: '',
    after: '',
  ));

  final speakerRoles = <String, NovelVoiceRole>{};
  var unknownTurns = 0;
  final segments = <NovelVoiceSegment>[];
  void add(String text, NovelVoiceRole role) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    if (segments.isNotEmpty && segments.last.role == role) {
      final last = segments.removeLast();
      segments.add(NovelVoiceSegment('${last.text}$trimmed', role));
    } else {
      segments.add(NovelVoiceSegment(trimmed, role));
    }
  }

  for (final part in raw) {
    if (!part.dialogue) {
      add(part.text, NovelVoiceRole.narration);
      continue;
    }
    // 后置归属（”他说道）比前置旁白更贴这句对话，先看后面。
    final afterLabel = _afterLabel(part.after);
    final beforeLabel = _beforeLabel(part.before);
    final label = afterLabel ?? beforeLabel;
    NovelVoiceRole? role;
    if (label != null && speakerRoles.containsKey(label)) {
      role = speakerRoles[label];
    } else {
      role =
          _afterClue(part.after) ??
          _beforeClue(part.before) ??
          _labelNameRole(label);
      if (role == null && label != null) {
        // 有名字无线索：按首次出现顺序男女交替定性别，全章稳定。
        role = speakerRoles.length.isEven
            ? NovelVoiceRole.male
            : NovelVoiceRole.female;
      }
      if (label != null && role != null) speakerRoles[label] = role;
    }
    role ??= (unknownTurns++).isEven
        ? NovelVoiceRole.male
        : NovelVoiceRole.female;
    add(part.text, role);
  }
  return segments;
}
