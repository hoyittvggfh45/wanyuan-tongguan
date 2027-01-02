// 女优模块：模型与纯逻辑（归一化、去重合并、名气分、硬线过滤）。
//
// 数据口径（2026-11-17 用户令 + 三家名册补令 + 2026-11-20 合并新规）：
// - 人物三家合并：潮流名册 + whos.tv + MissAV，按归一化名字去重；
// - 作品按（站，归一化番号）去重：同番号两站各留一条，各算一条可播
//   线路；无番号的按（站，归一化标题）去重；番号与播放链接完全一样
//   才算重复（那是爬取文件递增更新的精确重复口径，见兜底加载器）；
// - 站点来源信息只在内部流转（封面解析、探活），界面任何地方不显示。

/// 硬线词表：与潮流 jar 版分类过滤（ZakaChaoliu.BLOCKED_CAT_WORDS）
/// 同一套，一字不改；命中即整条剔除（人物整人不要、作品整部不要），
/// 绝不拿命中条目验播，绝不在界面与日志里引用命中原文。
const actressBlockedWords = <String>{
  '萝莉',
  '幼女',
  '初中生',
  '小学生',
  '未成年',
  '幼齿',
  'loli',
};

/// 文本是否含硬线词：大小写不敏感的子串匹配，与 jar 版过滤同一语义。
bool actressTextBlocked(String text) {
  if (text.isEmpty) return false;
  final lower = text.toLowerCase();
  for (final word in actressBlockedWords) {
    if (lower.contains(word)) return true;
  }
  return false;
}

/// 简繁/异体字归一对表（2026-12-20 用户令：女优库就因为简体和
/// 繁体不一样又新建一个要合并）：每两个字一对，前字归一成后字
/// （繁体/日式异体→简体），覆盖现行女优库全部名字用字+常用异体。
/// 库侧同口径见 yk8_merge name_norm.py，壳侧显示归一兜底同认此键。
const _actressNameS2tPairs =
    '『‘』’ヮワヰイヱエヵカヶケ並并乗乘乾干亀龟亜亚亞亚仮假伝传併并來来係系倉仓倖幸倫伦倹俭備备働动僕仆優优兎兔児儿兒儿內内'
    '円圆凜凛処处別别則则剛刚剤剂剰剩効效勅敕動动務务勝胜勢势勲勋単单厳严収收吳吴呂吕員员啓启噴喷嚮向団团図图國国園园圓圆圧压'
    '報报場场塚冢塩盐壇坛壌壤売卖壺壶壽寿夢梦奧奥姉姊姫姬婦妇嬌娇嬢娘実实宮宫實实寧宁寶宝対对専专尋寻岡冈峯峰島岛嵐岚嶺岭巣巢'
    '師师帰归幹干幾几庁厅広广廃废廣广強强彌弥後后従从徠徕徳德徴征徹彻応应恵惠悩恼悶闷愛爱態态慶庆憂忧憐怜憲宪憶忆懐怀戀恋戦战'
    '戶户抜拔拠据挙举挿插捜搜掛挂揚扬搾榨摂摄撃击撫抚斉齐斎齐於于昇升時时暁晓曉晓曖暧書书東东査查栄荣栞刊栢柏桜樱條条棗枣棲栖'
    '検检楓枫業业極极楽乐榮荣樂乐樞枢権权樫㭴樹树樺桦橋桥機机橫横檜桧檸柠櫻樱歓欢歩步歯齿歲岁殺杀毬球気气氷冰決决沖冲沢泽洩泄'
    '浄净浜滨涼凉淵渊淺浅済济渋涩湊凑湧涌湯汤準准溝沟溫温漢汉漣涟潔洁潤润澀涩澁涩澤泽濃浓濱滨瀧泷瀨濑灘滩為为烏乌無无燈灯爛烂'
    '獣兽獲获現现瑤瑶瑪玛環环產产産产甯宁畫画異异畳叠當当療疗癒愈発发皐皋盤盘眞真砕碎確确磯矶禮礼稟禀種种穂穗積积窓窗窪洼竜龙'
    '競竞筧笕節节範范築筑篠筿篤笃籐藤籠笼籬篱粋粹粛肃粧妆糸丝紀纪紅红紋纹納纳純纯紕纰紗纱紘纮紙纸級级紡纺紬䌷細细紺绀絃弦組组'
    '絆绊結结絢绚絲丝絶绝絹绢継继続续綠绿維维綺绮綾绫綿绵緋绯緑绿緒绪線线緩缓縄绳縦纵繊纤織织繪绘繭茧羅罗聖圣聴听職职脅胁脇胁'
    '臓脏臨临與与舎舍舘馆舩船艦舰芸艺菫堇華华萬万葉叶葦苇蒔莳蒼苍蓮莲蕎荞蕪芜薊蓟薫薰藍蓝藺蔺蘭兰蛍萤螢萤術术衛卫裏里裡里製制'
    '複复覇霸見见規规視视覚觉親亲観观記记訪访設设証证詠咏詩诗話话詳详認认誕诞誘诱語语誠诚読读誾訚調调諏诹諒谅諭谕諸诸謎谜講讲'
    '謝谢謹谨護护貝贝貞贞財财貢贡貨货販贩貫贯責责貴贵費费賀贺資资賓宾賢贤質质賴赖跡迹車车軍军軒轩転转輔辅輝辉輩辈輪轮輸输轟轰'
    '辺边逓递連连週周進进遅迟遊游運运過过達达違违遙遥遠远選选遼辽邊边酔醉醬酱釈释針针鈍钝鈴铃鉄铁鉱矿銀银銭钱鋳铸錠锭錦锦錯错'
    '録录鍄𨱉鍋锅鎌镰鎬镐鎮镇鏑镝鏡镜鐘钟長长門门開开閑闲間间関关闘斗關关陣阵陳陈陸陆陽阳階阶際际雑杂雙双雛雏離离雲云電电霧雾'
    '靜静韓韩響响頂顶順顺須须領领頭头頼赖額额顔颜顕显願愿類类風风颯飒飛飞飯饭飲饮飴饴飼饲餅饼養养餡馅館馆饗飨馬马馳驰馴驯駅驿'
    '駆驱駐驻駒驹駿骏騎骑験验髄髓髏髅髪发魚鱼鮎鲇鮫鲛鳥鸟鳩鸠鳳凤鳴鸣鴨鸭鵜鹈鵝鹅鶏鸡鶴鹤鷲鹫鷹鹰鷺鹭麗丽麥麦齊齐齋斋龍龙';

final Map<int, int> _actressNameS2t = () {
  final map = <int, int>{};
  final runes = _actressNameS2tPairs.runes.toList();
  for (var i = 0; i + 1 < runes.length; i += 2) {
    map[runes[i]] = runes[i + 1];
  }
  return map;
}();

/// 名字归一化键：去括号别名段、去空白与分隔符、全角转半角、小写、
/// 简繁/异体归一、平假名转片假名。去重只认这个键，显示永远用原始
/// 名字。波多野结衣/波多野結衣/波多野 結衣同键。
String actressNameKey(String name) {
  final stripped = name.replaceAll(RegExp(r'[（(].*?[)）]'), '');
  final buf = StringBuffer();
  for (final rune in stripped.runes) {
    var r = rune;
    if (r >= 0xFF01 && r <= 0xFF5E) r -= 0xFEE0; // 全角→半角
    if (r >= 0x3041 && r <= 0x3096) r += 0x60; // 平假名→片假名
    r = _actressNameS2t[r] ?? r;
    final ch = String.fromCharCode(r);
    if (' \u3000\u00A0·・-_~〜.。\'’'.contains(ch)) continue;
    buf.write(ch);
  }
  return buf.toString().toLowerCase();
}

/// 名字切别名：潮流名册的 n 字段含逗号分隔的别名；`、` 与中文逗号
/// 同样切分。返回去重后的非空原形（不做归一化，归一化在比对时做）。
List<String> actressNameVariants(String rawName) {
  final seen = <String>{};
  final out = <String>[];
  for (final part in rawName.split(RegExp(r'[,，、]'))) {
    final name = part.trim();
    if (name.isEmpty) continue;
    if (seen.add(actressNameKey(name))) out.add(name);
  }
  return out;
}

/// 番号归一函数族（2026-11-29 用户令＋双边对齐）：带渠道序号
/// 前缀的番号（001hmnf-071）搜不到——修法必须是算法规则、不
/// 许对现存数据打补丁；凡人/火蚁两边键集口径一致（函数名与
/// 规则与火蚁侧同题批逐字对齐）：
///
/// - [normalizeAvCode]：**全形键**，原始口径不可动（chaoliu.py
///   `_code_key` 同口径、存量 code_key 都是它写的）：清理后
///   `字母+去前导零数字`；数字开头的串提键失败、清理形原样。
/// - [avCodeStripSerialPrefix]：对已清理串（大写、仅字母数字）
///   剥序号前缀：打头 **2–4 位数字**＋其后字母开头且含数字 →
///   剥数字段；1 位不剥（1PONDO 保全形）；纯数字/日期形不剥
///   （余下无字母）。纯算法、不枚举前缀、不查库。
/// - [canonicalAvCodeKey]：**正番号规范键** =
///   normalizeAvCode(剥前缀(清理(番号)))。新写入的 code_key、
///   线路缓存键、搜索框番号键统一用它。
/// - [avCodeMatchKeys]：{全形键, 规范键} 两键集合——相等类
///   判定一律比两集合有无交集（[avCodesMatch]）：前缀形与正
///   番号互认；真数字厂牌（259LUXU/10MUSUME）的全形键保留在
///   集合里，与正番号规范键各表一面；近似番号不串片。
/// - [avCodeBareForm]：剥前缀后的带横杠正番号（HMNF-071 式，
///   横杠位置与数字前导零原样），供 vod_id 原始形 LIKE 与候
///   选集补候选；无前缀可剥时回 null，只加候选不删候选。
///
/// [actressCanonicalCode] 是凡人侧的种子/候选形态（带横杠正
/// 番号）：剥离口径**比键规则保守**——只剥 0 填充 3 位序号
/// （用户实报形态），因为它要当搜索种子字符串发给外部站点，
/// 数字厂牌全形发送更稳；一切相等判定不靠它、只靠上面的键
/// 集合，所以两边键集不受影响。
///
/// 算法（可复现，逐步）：
/// 1. 去首尾空白、全大写；空格/下划线折成连字符、连字符折叠、
///    去首尾连字符。下文的「头」指最后一个连字符之前的部分。
/// 2. FC2 系先行：`FC2-PPV-数字` / `FC2-数字`（5–7 位，连写
///    `FC2PPV数字` 同）原样定形，前缀剥离只许出现在 FC2 之前。
/// 3. 标准形（带连字符：`头-数字尾`，数字尾 2–8 位纯数字；或
///    连写：`字母头+数字尾`）：头里含字母才认（纯数字头如加勒
///    比日期码 `011516-001` 不是番号、不动）。
/// 4. **渠道序号前缀剥离**：头以「恰好 3 位、首位为 0 的数字」
///    开头且其后紧跟字母时，剥掉这 3 位（`001HMNF-071` →
///    `HMNF-071`、`016DHT-0282` → `DHT-0282`、`003T28-262` →
///    `T28-262`）。首位非 0 的数字开头厂牌是番号本体的一部分
///    （200GANA、300MIUM、259LUXU、1PONDO 等素人系厂牌），
///    一律不剥；位数不是 3 位的也不剥。
/// 5. 不合以上任何形态的输入（名字、标题、纯数字等）只做
///    第 1 步清洗后原样返回——归一只认番号形态，绝不误伤。
///
/// 搜索种子、详情页提番号、在线源查询词都用这个规范形；
/// 相等判定用 [avCodeMatchKeys] 键集合、包含匹配用
/// [actressCodeAlnumKey]，全入口不许再自写番号清洗规则。
String actressCanonicalCode(String raw) {
  var s = raw.trim().toUpperCase();
  if (s.isEmpty) return '';
  s = s.replaceAll(RegExp(r'[\s_]+'), '-');
  s = s.replaceAll(RegExp(r'-{2,}'), '-');
  s = s.replaceAll(RegExp(r'^-+|-+$'), '');
  // FC2 系（可带渠道前缀）：定形 FC2-PPV-数字 / FC2-数字。
  final fc2Sep = RegExp(r'^(?:0\d{2})?FC2-(PPV-)?(\d{5,7})$').firstMatch(s);
  if (fc2Sep != null) {
    return 'FC2-${fc2Sep.group(1) ?? ''}${fc2Sep.group(2)}';
  }
  final fc2PpvJoined = RegExp(r'^(?:0\d{2})?FC2PPV(\d{5,7})$').firstMatch(s);
  if (fc2PpvJoined != null) return 'FC2-PPV-${fc2PpvJoined.group(1)}';
  final fc2Joined = RegExp(r'^(?:0\d{2})?FC2(\d{5,7})$').firstMatch(s);
  if (fc2Joined != null) return 'FC2-${fc2Joined.group(1)}';
  // 带连字符的标准形：头（字母数字、可含数字如 T28）+ 数字尾。
  final separated = RegExp(r'^([A-Z0-9]+)-(\d{2,8})$').firstMatch(s);
  if (separated != null) {
    final head = separated.group(1)!;
    if (!head.contains(RegExp(r'[A-Z]'))) return s;
    return '${_stripChannelSerialPrefix(head)}-${separated.group(2)}';
  }
  // 连写标准形：可选渠道前缀 + 字母头（2–8 位）+ 数字尾。
  final joined = RegExp(r'^(0\d{2})?([A-Z]{2,8})(\d{2,8})$').firstMatch(s);
  if (joined != null) return '${joined.group(2)}-${joined.group(3)}';
  return s;
}

/// 渠道序号前缀剥离：头以「恰好 3 位、首位 0、其后紧跟字母」
/// 开头时剥掉这 3 位，其余原样（见 [actressCanonicalCode] 第 4 步）。
String _stripChannelSerialPrefix(String head) {
  final match = RegExp(r'^0\d{2}([A-Z].*)$').firstMatch(head);
  return match != null ? match.group(1)! : head;
}

/// 番号全形键（原始口径，**不可动**：chaoliu.py `_code_key`
/// 逐字同口径、存量 code_key 都是它写的）：去全部非字母数字
/// 后 `前缀+去前导零的数字`（SSIS-00123 → SSIS123）；数字开
/// 头提键失败、清理形原样返回（001HMNF-071 → 001HMNF071）。
/// 前缀形与正番号的互认靠 [canonicalAvCodeKey] 与
/// [avCodeMatchKeys]，不在本函数里做。
String normalizeAvCode(String code) {
  final cleaned = code.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]'), '');
  final match = RegExp(r'^([A-Z]+)0*(\d+)$').firstMatch(cleaned);
  if (match != null) return '${match.group(1)}${match.group(2)}';
  return cleaned;
}

/// 番号清理串：大写＋去全部非字母数字（[normalizeAvCode]
/// 的前半段，键族内部共用）。
String _cleanAvCodeText(String code) =>
    code.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]'), '');

/// 序号前缀剥离（已清理串口径）：打头 2–4 位数字、其后以字
/// 母开头且含数字 → 剥掉数字段；否则原样。1 位数字不剥
/// （1PONDO 的 1 是厂牌本体）；纯数字/日期形余下无字母、
/// 不剥（003826-001 这类本身即番号）。
String avCodeStripSerialPrefix(String cleaned) {
  final match = RegExp(r'^(\d{2,4})([A-Z][A-Z0-9]*)$').firstMatch(cleaned);
  if (match == null) return cleaned;
  final rest = match.group(2)!;
  if (!rest.contains(RegExp(r'[0-9]'))) return cleaned;
  return rest;
}

/// 正番号规范键：清理 → 剥序号前缀 → 全形键口径收尾
/// （001hmnf-071 → HMNF71、016dht-0282 → DHT282）。新写入
/// 的 code_key、线路缓存键、搜索框番号键统一用它；正番号
/// 本身的规范键与全形键相同，存量条目不受影响。
String canonicalAvCodeKey(String code) =>
    normalizeAvCode(avCodeStripSerialPrefix(_cleanAvCodeText(code)));

/// 等价键集合：{全形键, 规范键}（相同时只一项）。相等类
/// 判定一律比两个番号的键集合有无交集——前缀形与正番号
/// 互认，真数字厂牌靠全形键保全形，近似番号不串片。
Set<String> avCodeMatchKeys(String code) =>
    {normalizeAvCode(code), canonicalAvCodeKey(code)}..remove('');

/// 两番号是否同一部：等价键集合有交集即认（见
/// [avCodeMatchKeys]）。空键永不认亲。
bool avCodesMatch(String a, String b) {
  if (a.trim().isEmpty || b.trim().isEmpty) return false;
  final keysA = avCodeMatchKeys(a);
  if (keysA.isEmpty) return false;
  return keysA.intersection(avCodeMatchKeys(b)).isNotEmpty;
}

/// 剥前缀后的带横杠正番号（bare 形）：按原串切掉打头数字
/// 段、余下原样保留（横杠位置与数字前导零不动：016dht-0282
/// → DHT-0282），供 vod_id 原始形 LIKE 与反查候选集补候选；
/// 无前缀可剥时回 null。切完用规范键一致性校验兜底，只加
/// 候选不删候选。
String? avCodeBareForm(String code) {
  final text = code.trim();
  final match = RegExp(r'^\d{2,4}(?=[A-Za-z])').firstMatch(text);
  if (match == null) return null;
  final bare = text.substring(match.end).toUpperCase();
  if (bare.isEmpty) return null;
  if (canonicalAvCodeKey(bare) != canonicalAvCodeKey(text)) return null;
  return bare;
}

/// 番号字母数字键：由规范形派生、**保留数字尾前导零**——给
/// 「标题/文件名里包含目标番号」这类包含匹配用（包含判定要
/// 求目标串在原文里逐字连排，前导零不能去）。渠道前缀已剥：
/// `001hmnf-071` 的键是 HMNF071，能在 `001HMNF071…` 里命中。
String actressCodeAlnumKey(String code) =>
    actressCanonicalCode(code).replaceAll(RegExp(r'[^A-Z0-9]'), '');

/// 搜索框里的番号键：输入像番号时返回**正番号规范键**
/// （[canonicalAvCodeKey]，搜索框番号键单一口径），否则
/// null。像番号 = 规范键至少 3 位、同时含字母与数字
/// （SSIS-123、abw123、FC2-PPV-1234567 都认；纯名字、纯数
/// 字、纯字母都不认）。返回的键只含大写字母与数字，可直接
/// 拼进 SQL LIKE（无通配符）。
String? actressCodeQueryKey(String query) {
  final key = canonicalAvCodeKey(query.trim());
  if (key.length < 3) return null;
  if (!RegExp(r'[A-Z]').hasMatch(key)) return null;
  if (!RegExp(r'[0-9]').hasMatch(key)) return null;
  return key;
}

/// 火蚁侧旧名：与 [avCodesMatch] 同义（键集合交集判定），搬运
/// 文件多处按此名调用，保留为别名，口径随凡人键集。
bool avCodeKeysOverlap(String a, String b) => avCodesMatch(a, b);

/// 一段文本是不是磁力哈希串本身：`magnet-<32~40 位十六进制>`
/// （磁力合并造的合成主键形态）、`magnet:?xt=...` 链接原文、
/// 或纯 32~40 位十六进制哈希。这类串是机器键、不是人看的
/// 名字，任何界面都不许拿它当标题/番号显示（2026-11-29
/// 用户铁律「标题不应该要磁力做标题」）。
bool isMagnetHashText(String text) {
  final value = text.trim();
  if (value.isEmpty) return false;
  if (value.toLowerCase().startsWith('magnet:?')) return true;
  if (RegExp(r'^magnet-[0-9a-f]{16,}$', caseSensitive: false).hasMatch(value)) {
    return true;
  }
  if (RegExp(r'^[0-9a-f]{32,40}$', caseSensitive: false).hasMatch(value)) {
    return true;
  }
  return false;
}

/// 显示名清洗（磁力作品铁律）：优先级钉死——真标题 → 真番
/// 号（[code] 不是哈希时）→ 中性占位「未命名作品」；标题或
/// 番号本身是磁力哈希串时一律跳过，绝不回落到哈希串。库本
/// 体不改，清洗只发生在读/显示层。
String magnetSafeDisplayTitle(String title, String code) {
  final t = title.trim();
  if (t.isNotEmpty && !isMagnetHashText(t)) return t;
  final c = code.trim();
  if (c.isNotEmpty && !isMagnetHashText(c)) return c;
  return '未命名作品';
}

/// 姓名分组键：通讯录式首字母分组，只看每个候选名字的首字符，不猜读音。
/// - 拉丁字母开头 → 该大写字母；
/// - 假名开头 → 按五十音行换算（あ行→A、か行→K、さ行→S、た行→T、
///   な行→N、は行→H、ま行→M、や行→Y、ら行→R、わ行→W，片假名同行）；
/// - 汉字/数字/其他开头 → 看别名里有没有拉丁或假名开头的名字，有则
///   用它的键；都没有 → '#'（未归类组，排在最后）。
String actressGroupKey(String displayName, [List<String> aliases = const []]) {
  for (final candidate in [displayName, ...aliases]) {
    final key = _groupKeyForFirstChar(candidate);
    if (key != null) return key;
  }
  return '#';
}

String? _groupKeyForFirstChar(String name) {
  final trimmed = name.trim();
  if (trimmed.isEmpty) return null;
  final rune = trimmed.runes.first;
  if (rune >= 0x41 && rune <= 0x5A) return String.fromCharCode(rune);
  if (rune >= 0x61 && rune <= 0x7A) return String.fromCharCode(rune - 0x20);
  // 片假名与平假名差 0x60，归一到平假名再按行查。
  final hira = rune >= 0x30A1 && rune <= 0x30FA ? rune - 0x60 : rune;
  if (hira < 0x3041 || hira > 0x3093) return null;
  if (hira <= 0x304A) return 'A';
  if (hira <= 0x3054) return 'K';
  if (hira <= 0x305E) return 'S';
  if (hira <= 0x3069) return 'T';
  if (hira <= 0x306E) return 'N';
  if (hira <= 0x307D) return 'H';
  if (hira <= 0x3082) return 'M';
  if (hira <= 0x3088) return 'Y';
  if (hira <= 0x308D) return 'R';
  return 'W';
}

/// 无番号作品的标题去重键：小写、去空白与常见标点。只在番号为空时
/// 用作去重键，同一人物内有效。
String actressTitleKey(String title) => title.toLowerCase().replaceAll(
  RegExp(r'''[\s\-_·•:：,，。.!！?？()（）\[\]"'“”''/]'''),
  '',
);

/// 性别筛选：与浏览列表、排行榜同一口径。
/// [domesticFemale] 国产女优（2026-12-16 用户令，摆在男优/女优旁）：
/// 非男优且名下有分类含「国产」的作品（国产/国产原创/国产视频/
/// 国产剧情/国产自拍等都算，不只精确「国产」一类）。
/// [censoredFemale]/[uncensoredFemale] 有码女优/无码女优
/// （2026-12-18 用户问「有码女优和无码女优 看看那个网站有」）：
/// 核查结论是没有站点按「女优」分有码/无码（MissAV 只有女优
/// 一览/排行+无码流出作品分类，nvku/123AV/JavDB 只有有码/
/// 无码作品分类），但女优库作品分类带标记（missav5 实查：
/// 有码类作品女优 31510 人、无码类 2161 人），故按国产女优
/// 同口径现算：非男优且名下有分类含「有码」/「无码」的作品
/// （日本有码/有码中文字幕、日本无码/无码中文字幕等都算；
/// 一人可同时进两边，实查重叠 1859 人）。
enum ActressSexFilter {
  all,
  female,
  male,
  domesticFemale,
  censoredFemale,
  uncensoredFemale,
}

extension ActressSexFilterCategory on ActressSexFilter {
  /// 按作品分类关键词筛人的筛选值对应的关键词（国产/有码/无码），
  /// 其余筛选回 null。
  String? get workCategoryKeyword => switch (this) {
    ActressSexFilter.domesticFemale => '国产',
    ActressSexFilter.censoredFemale => '有码',
    ActressSexFilter.uncensoredFemale => '无码',
    _ => null,
  };

  /// 是否「女优+作品分类」型筛选（性别口径同女优：非确认男优）。
  bool get isFemaleCategory => workCategoryKeyword != null;

  /// 有码/无码作品拆分关键词（2026-12-22 用户令「有码女优
  /// 要把女优作品分成有码作品和无码作品」）：选有码女优/
  /// 无码女优时，名单卡作品数只数该类作品、点开详情也只
  /// 出该类作品，不再两边都是全量数与全量作品。国产女优
  /// 不在此列（只拆有码/无码），回 null。
  String? get workSplitKeyword => switch (this) {
    ActressSexFilter.censoredFemale => '有码',
    ActressSexFilter.uncensoredFemale => '无码',
    _ => null,
  };
}

/// 女优分类（数据库 actress_class 动态分类，2026-12-22 用户令
/// 「爱威奶女优分类动态展示」）：分类名与人数全从库里现读，
/// 壳里不写死名单——以后合库标了新分类名，筛选条自动多一枚
/// 芯片。爱威奶站方类型（日本AV/VR女友/国产麻豆/素人女友/
/// 国籍模特/SWAG/of博主/AI明星）随 yk99 入库，一人可多分类，
/// 名单按名字归并去重、一人一张卡。
class ActressClassInfo {
  const ActressClassInfo(this.name, this.count);
  final String name;
  final int count;
}

/// 素人归属桶名（2027-01-02 用户令「原来的演员里面的素人，
/// 要放素人女友里」）：「素人」不是真人、是素人作品的归属
/// 桶（yyk-v6 数据层恢复 actresses 素人行 + actress_class
/// 素人女友 + 素人标签作品关联）。名单口径：只在选了
/// [actressAmateurClassName] 分类时出卡，普通名单（全部/
/// 女优/男优/榜单/轮播）不显示，免得 14 万部的大桶霸榜
/// 第一；用户明确搜素人、或按厂商筛（素人桶名下有一本道
/// 等作品，2026-12-18 厂商筛选令）时照常出卡。
const actressAmateurBucketName = '素人';

/// 素人桶归入的动态分类名（actress_class.class_name）。
const actressAmateurClassName = '素人女友';

/// 当前筛选下素人桶是否出卡（名单/计数各分支共用同一
/// 口径）：选了素人女友分类、搜的词能命中「素人」、或按
/// 厂商筛时可见，其余一律排除。
bool actressAmateurBucketVisible({
  String className = '',
  String query = '',
  String maker = '',
}) {
  if (className == actressAmateurClassName) return true;
  if (maker.isNotEmpty) return true;
  final q = query.trim();
  return q.isNotEmpty && actressAmateurBucketName.contains(q);
}

/// 动态分类芯片口径（2026-12-22 用户口径：顶部一行按数据
/// 库分类动态生成，日本AV已在库里归日本女优、国产麻豆归
/// 国产女优、其余照原名）：空名与零人数去掉，同名去重留
/// 人数大的，按人数倒序、同数按名字。纯函数，单测直验。
List<ActressClassInfo> actressDynamicClassChips(
  Iterable<ActressClassInfo> rows,
) {
  final byName = <String, int>{};
  for (final row in rows) {
    final name = row.name.trim();
    if (name.isEmpty || row.count <= 0) continue;
    if (row.count > (byName[name] ?? 0)) byName[name] = row.count;
  }
  final out = [for (final e in byName.entries) ActressClassInfo(e.key, e.value)]
    ..sort((a, b) {
      final byCount = b.count.compareTo(a.count);
      return byCount != 0 ? byCount : a.name.compareTo(b.name);
    });
  return out;
}

/// 厂商筛选（2026-12-18 用户令「素人哪些有一本道 厂商也给我
/// 筛选出来」+「还有一些前面是数字的番号」+「是数字番号的
/// 演员」）：库里没有厂商列（missav5 瘦身库 videos 只有
/// vod_id/title/category），厂商按作品现算三路证据任一命中
/// 即归属——番号厂牌前缀（一本道在库里有 1pondo-/pondo- 两
/// 种写法）、标题带厂商名（素人桶里大量 lsp- 哈希 id 的一本
/// 道作品只在标题写「1Pondo 一本道 041323_001」，不认标题
/// 就漏掉大半）、分类名就是厂商名（麻豆传媒等国产厂）。
/// [key] 是筛选键：已知厂商用固定键，未知厂牌用 `brand:<前
/// 缀>`，分类厂商用 `cat:<分类名>`，数字番号用 [numericKey]
/// （vod_id 数字开头：6 位日期码 041613_001 类 + 259luxu/
/// 10musume/1pondo 等数字+字母厂牌，missav5 实查 10709 部、
/// 已关联演员 9326 部；日期码本身分不清一本道/东京热/加勒
/// 比，不硬塞给某一家，只进「数字番号」一档）。
class ActressMaker {
  const ActressMaker(
    this.key,
    this.label, {
    this.brandPrefixes = const [],
    this.titleKeywords = const [],
  });

  final String key;
  final String label;

  /// 番号厂牌前缀（小写，vod_id 以「前缀-」或「前缀_」打头）。
  final List<String> brandPrefixes;

  /// 标题关键词（小写比对，任一出现即归属）。
  final List<String> titleKeywords;

  static const numericKey = 'numeric';

  bool get isNumeric => key == numericKey;
}

/// 已知厂商表（无码厂 + 素人系厂牌 + 数字番号档，顺序即厂商
/// 弹窗里的摆位；计数为 0 的不摆）。一本道 missav5 实查：
/// 三路证据并集 1663 部、关联演员 126 人（素人桶占 969 部），
/// 未关联 552 部（无演员行，名单筛人自然筛不到，见交卷）。
const kActressMakers = <ActressMaker>[
  ActressMaker(
    '1pondo',
    '一本道',
    brandPrefixes: ['1pondo', 'pondo'],
    titleKeywords: ['一本道', '1pondo'],
  ),
  ActressMaker(ActressMaker.numericKey, '数字番号'),
  ActressMaker(
    'tokyohot',
    '东京热',
    brandPrefixes: ['tokyohot'],
    titleKeywords: ['东京热', '東京熱', '东热', 'tokyohot', 'tokyo-hot', 'tokyo hot'],
  ),
  ActressMaker(
    'caribbeancom',
    'Caribbeancom',
    brandPrefixes: ['caribbeancom', 'caribbeancompr'],
    titleKeywords: ['caribbeancom', '加勒比'],
  ),
  ActressMaker('heyzo', 'HEYZO', brandPrefixes: ['heyzo']),
  ActressMaker(
    '10musume',
    '10musume',
    brandPrefixes: ['10musume', 'musume'],
    titleKeywords: ['10musume', '天然むすめ'],
  ),
  ActressMaker(
    'pacopacomama',
    'pacopacomama',
    brandPrefixes: ['pacopacomama'],
    titleKeywords: ['pacopacomama', 'パコパコママ'],
  ),
  ActressMaker(
    'gachinco',
    'Gachinco',
    brandPrefixes: ['gachinco'],
    titleKeywords: ['gachinco', 'ガチん娘'],
  ),
  ActressMaker('xxxav', 'XXX-AV', brandPrefixes: ['xxxav', 'xxx']),
  ActressMaker(
    'marriedslash',
    '人妻斩',
    brandPrefixes: ['marriedslash'],
    titleKeywords: ['人妻斩', '人妻斬り', '人妻斩り', '人妻斬', 'marriedslash'],
  ),
  ActressMaker(
    'naughty4610',
    '顽皮4610',
    brandPrefixes: ['h4610', 'naughty4610'],
  ),
  ActressMaker(
    'naughty0930',
    '顽皮0930',
    brandPrefixes: ['h0930', 'c0930', 'naughty0930'],
  ),
  ActressMaker('siro', 'SIRO', brandPrefixes: ['siro']),
  ActressMaker('luxu', 'LUXU', brandPrefixes: ['luxu', '259luxu']),
  ActressMaker('gana', 'GANA', brandPrefixes: ['gana', '200gana', '00gana']),
  ActressMaker('maan', 'PRESTIGE', brandPrefixes: ['maan']),
  ActressMaker(
    'scute',
    'S-CUTE',
    brandPrefixes: ['scute', '229scute', '29scute'],
  ),
  ActressMaker('ara', 'ARA', brandPrefixes: ['ara']),
  ActressMaker('fc2', 'FC2', brandPrefixes: ['fc2', 'fc2ppv']),
];

/// 按筛选键查已知厂商（brand:/cat: 动态键回 null）。
ActressMaker? actressMakerOf(String key) {
  for (final maker in kActressMakers) {
    if (maker.key == key) return maker;
  }
  return null;
}

/// 厂商筛选键的显示名：已知厂商用表内名，brand: 前缀大写，
/// cat: 用分类名本身，空键回空。
String actressMakerLabel(String key) {
  if (key.isEmpty) return '';
  final known = actressMakerOf(key);
  if (known != null) return known.label;
  if (key.startsWith('brand:')) return key.substring(6).toUpperCase();
  if (key.startsWith('cat:')) return key.substring(4);
  return key;
}

/// 一部作品（番号/标题/分类）是否归属某厂商筛选键——内存版
/// 与单测共用的纯函数口径，与 SQL 版谓词同一语义。
bool actressWorkMatchesMaker(
  String makerKey, {
  required String code,
  required String title,
  required String category,
}) {
  if (makerKey.isEmpty) return true;
  final lowerCode = code.trim().toLowerCase();
  if (makerKey == ActressMaker.numericKey) {
    return lowerCode.isNotEmpty &&
        lowerCode.codeUnitAt(0) >= 0x30 &&
        lowerCode.codeUnitAt(0) <= 0x39;
  }
  if (makerKey.startsWith('brand:')) {
    final brand = makerKey.substring(6).toLowerCase();
    return lowerCode.startsWith('$brand-') || lowerCode.startsWith('${brand}_');
  }
  if (makerKey.startsWith('cat:')) {
    return category.trim() == makerKey.substring(4);
  }
  final maker = actressMakerOf(makerKey);
  if (maker == null) return false;
  for (final prefix in maker.brandPrefixes) {
    if (lowerCode.startsWith('$prefix-') ||
        lowerCode.startsWith('${prefix}_')) {
      return true;
    }
  }
  final lowerTitle = title.toLowerCase();
  for (final keyword in maker.titleKeywords) {
    if (lowerTitle.contains(keyword)) return true;
  }
  return category.contains(maker.label);
}

/// 浏览排序：作品数从多到少，或名字升序，或最近更新（入库作品里
/// 最新作品日期倒序，无入库作品的人沉底）。
enum ActressSort { worksDesc, nameAsc, recentDesc }

extension ActressSortLabel on ActressSort {
  String get label => switch (this) {
    ActressSort.worksDesc => '按作品数',
    ActressSort.nameAsc => '按名字',
    ActressSort.recentDesc => '最近更新',
  };
}

/// 女优库左上角站点筛选：默认全部；选站后兜底数据与现爬都只走该站。
/// mjv = mjv011.com（潮流蜘蛛），whos = whos.tv（validator.nu 列表通道现爬）。
/// 片库站是动态项：站 id 即片库里的站 id、显示名即站名（见
/// [actressSiteFilterOptions]），与 mjv/whos 同一筛选语义。
class ActressSiteFilter {
  const ActressSiteFilter(this.siteId, this.label);

  static const all = ActressSiteFilter('all', '全部');
  static const mjv = ActressSiteFilter('mjv', 'mjv');
  static const whos = ActressSiteFilter('whos', 'whos');

  /// 站 id：'all' / 'mjv' / 'whos' / 片库站 id。
  final String siteId;

  /// 下拉里显示的名字：mjv/whos 用站 id 本身，片库站用站名。
  final String label;

  @override
  bool operator ==(Object other) =>
      other is ActressSiteFilter && other.siteId == siteId;

  @override
  int get hashCode => siteId.hashCode;
}

/// 第二排册别筛选：名册库按名册自带的标签字段筛（潮流名册 c 字段）；
/// 视频库（女优库.db）没有名册标签列，按视频主分类筛人（见
/// ActressDatabase.listPersons 视频库分支：tag 值当 main_category 用）。
/// 无标签的人物（whos/MissAV 名册不带标签）只进 [all]，不进分册。
/// 2026-11-24 用户令：数据库里有的分类全进这排，接在欧美后面平铺
/// （国产/4K/动漫/三级/其他，值取自 video_category.main_category
/// 在重合并库里的 DISTINCT 值，空值不单独成类）；名册里没有这些
/// 标签，名册库上点它们是空列表（不是 bug，是名册没这个维度）。
enum ActressTagFilter {
  all('三册全部', ''),
  coded('有码', '有码'),
  uncoded('无码', '无码'),
  western('欧美', '欧美'),
  domestic('国产', '国产'),
  fourK('4K', '4K'),
  anime('动漫', '动漫'),
  sanji('三级', '三级'),
  other('其他', '其他');

  const ActressTagFilter(this.label, this.tagValue);

  final String label;

  /// 匹配的标签值：空表示不过滤。
  final String tagValue;
}

/// 名册源标识：只在内部流转，界面不显示。
enum ActressRosterSourceId { chaoliu, whos, missav }

/// 名册拉回的一条人物（单源视角，合并前）。
class RosterPerson {
  const RosterPerson({
    required this.source,
    required this.sourceId,
    required this.name,
    this.sex = '',
    this.avatarUrl = '',
    this.tags = const [],
    this.worksHint = 0,
    this.recommended = false,
    this.rating,
    this.exactWorks = 0,
    this.aliases = const [],
    this.about = const {},
  });

  final ActressRosterSourceId source;

  /// 源内身份：潮流 actors.json 的 id、whos 的 slug、MissAV 的人物
  /// 相对路径。只用于取该人作品清单，界面不显示。
  final String sourceId;

  /// 原始名字（可能含逗号分隔的别名，合并时切分）。
  final String name;
  final String sex;
  final String avatarUrl;
  final List<String> tags;

  /// 名册自带的作品数提示（潮流 t 字段）；whos/MissAV 列表页没有，
  /// 为 0，作品数以实际同步到的作品行数为准。
  final int worksHint;

  /// 潮流名册 c 字段含“推荐”：编辑推荐，计入名气分。
  final bool recommended;

  /// whos 卡片/详情评分（0–10）；其余源没有，为 null。
  final double? rating;

  /// whos 卡片“ N 部作品”的精确数；0 = 未知，与 [worksHint]
  /// 分开存，互不覆盖。
  final int exactWorks;

  /// whos 卡片上的别名（独立字段，不在名字里）；合并时并入别名集。
  final List<String> aliases;

  /// whos 人物页的简介键值对（生日/身高/三围/出道年等）；whos 独有。
  final Map<String, String> about;
}

/// 名册源对应的视频站源 id（同步入库的作品封面直取用）：
/// - MissAV 名册的作品封面走 MissAV 视频站取详情；
/// - whos 封面只在 XOR 开关打开时才有，站源记 'whos'；
/// - 潮流名册不带封面，记空（有封面的条目不认站源、不写封面）。
String actressRosterCoverSource(ActressRosterSourceId source) =>
    switch (source) {
      ActressRosterSourceId.missav => 'jar:missav30:ZakaMissav',
      ActressRosterSourceId.whos => 'whos',
      ActressRosterSourceId.chaoliu => '',
    };

/// 名册拉回的一部作品（单源视角）。
class RosterFilm {
  const RosterFilm({
    required this.code,
    this.title = '',
    this.date = '',
    this.coverUrl = '',
    this.detailUrl = '',
    this.category = '',
  });

  /// 原始番号文本（可能为空，如 whos 标题里提不到番号的条目）。
  final String code;
  final String title;
  final String date;

  /// 作品爬取/镜像时的列表分类（如 mjv 的“中文字幕”/“国产自拍”/
  /// “无码破解”，由 json 的 type_name 或现爬的分类名来）；名册源
  /// 的作品清单没有分类时为空，不编假分类。入库后供详情页分类
  /// 筛选用；空分类的作品只在“全部”里显示，不丢数据。
  final String category;

  /// 封面直链：whos 只在 XOR 开关打开时解析，MissAV 同步时直接
  /// 取人物页 `.lozad` 图地址；开关关闭/无图时恒为空。
  final String coverUrl;

  /// 作品详情相对地址：whos 为影片页路径，MissAV 为视频页路径；
  /// 封面解析内部用（封面直取的站源见 [actressRosterCoverSource]）。
  final String detailUrl;

  String get codeKey => canonicalAvCodeKey(code);
  String get titleKey => actressTitleKey(title.isEmpty ? code : title);
}

/// 头像地址是否“像能加载”：非空、http(s)、有 host、路径不是根。
/// 裸域名（`https://v.hersav.me/`、`https://v.hersav.me`）没有可请求
/// 的图片路径，Image.network 必失败——这种地址不许占住归并里的坑位。
bool isLoadableAvatarUrl(String url) {
  final trimmed = url.trim();
  if (trimmed.isEmpty) return false;
  final uri = Uri.tryParse(trimmed);
  if (uri == null) return false;
  if (uri.scheme != 'http' && uri.scheme != 'https') return false;
  if (uri.host.isEmpty) return false;
  final path = uri.path;
  if (path.isEmpty || path == '/') return false;
  return true;
}

/// 头像归并：现有已有效时保留；现有无效、新候选有效时取新候选；
/// 两个都无效时保留现有（调用方决定留空还是旧值）。
String preferLoadableAvatar(String current, String candidate) {
  if (isLoadableAvatarUrl(current)) return current;
  if (isLoadableAvatarUrl(candidate)) return candidate;
  return current;
}

/// 本地库里合并后的一位演员：三家来源合并为一条，来源身份只存内部
/// 字段，界面只显示名字、头像、标签与作品数。
class ActressPerson {
  const ActressPerson({
    this.localId = 0,
    required this.displayName,
    this.aliases = const [],
    this.sex = '',
    this.avatarUrl = '',
    this.tags = const [],
    this.worksCount = 0,
    this.rosterWorks = 0,
    this.fromChaoliu = false,
    this.fromWhos = false,
    this.fromMissav = false,
    this.chaoliuId = '',
    this.whosSlug = '',
    this.missavPath = '',
    this.missavRank,
    this.recommended = false,
    this.filmsSyncedAt,
    this.enrichedAt,
    this.rating,
    this.exactWorks = 0,
    this.about = const {},
    this.whosRank,
  });

  final int localId;
  final String displayName;
  final List<String> aliases;
  final String sex;
  final String avatarUrl;
  final List<String> tags;

  /// 已入库的去重后作品行数（ films 同步后维护）。
  final int worksCount;

  /// 名册提示的作品数（取三家提示的最大值）：作品清单尚未同步时
  /// 界面显示用，同步完成后以 [worksCount] 为准。
  final int rosterWorks;

  final bool fromChaoliu;
  final bool fromWhos;
  final bool fromMissav;
  final String chaoliuId;
  final String whosSlug;
  final String missavPath;

  /// MissAV 排行名次（1 起）：名气分的主信号；未上榜为 null。
  final int? missavRank;
  final bool recommended;

  /// 任一源的作品清单同步完成时间（任一源完成即置），null = 还没
  /// 有任何一源的作品清单（首轮同步未跑到此人）。
  final int? filmsSyncedAt;

  /// 全站搜索补封面完成时间，null = 还没补过（下次打开继续补）。
  final int? enrichedAt;

  /// whos 评分（0–10）；三家都没有时为 null。
  final double? rating;

  /// whos 精确作品数；0 = 未知，与 [rosterWorks] 分开存。
  final int exactWorks;

  /// whos 人物页简介键值对；whos 独有，其余源不写。
  final Map<String, String> about;

  /// whos 日榜名次（1 起）：MissAV 无名次时的名气分后备信号，
  /// 只由排行阶段写，名册合并永不碰它（与 missavRank 同口径）。
  final int? whosRank;

  /// 界面显示的作品数：只算库里实际入库的作品数（2026-11-20 用户
  /// 令：要入库才算）。名册提示（rosterWorks，站方宣称数）不再
  /// 参与显示——同步未完成时宁可显示已入库的真实数，也不拿站方
  /// 宣称数充数；与 SQL 排序的 works_count 同一口径。
  int get displayWorks => worksCount;

  /// 该人在某源的身份 id（取作品清单用），没有返回 ''。
  String sourceIdFor(ActressRosterSourceId source) => switch (source) {
    ActressRosterSourceId.chaoliu => chaoliuId,
    ActressRosterSourceId.whos => whosSlug,
    ActressRosterSourceId.missav => missavPath,
  };

  bool hasSource(ActressRosterSourceId source) =>
      sourceIdFor(source).isNotEmpty;

  ActressPerson copyWith({
    int? localId,
    String? displayName,
    List<String>? aliases,
    String? sex,
    String? avatarUrl,
    List<String>? tags,
    int? worksCount,
    int? rosterWorks,
    bool? fromChaoliu,
    bool? fromWhos,
    bool? fromMissav,
    String? chaoliuId,
    String? whosSlug,
    String? missavPath,
    int? missavRank,
    bool? recommended,
    int? filmsSyncedAt,
    int? enrichedAt,
    double? rating,
    int? exactWorks,
    Map<String, String>? about,
    int? whosRank,
  }) => ActressPerson(
    localId: localId ?? this.localId,
    displayName: displayName ?? this.displayName,
    aliases: aliases ?? this.aliases,
    sex: sex ?? this.sex,
    avatarUrl: avatarUrl ?? this.avatarUrl,
    tags: tags ?? this.tags,
    worksCount: worksCount ?? this.worksCount,
    rosterWorks: rosterWorks ?? this.rosterWorks,
    fromChaoliu: fromChaoliu ?? this.fromChaoliu,
    fromWhos: fromWhos ?? this.fromWhos,
    fromMissav: fromMissav ?? this.fromMissav,
    chaoliuId: chaoliuId ?? this.chaoliuId,
    whosSlug: whosSlug ?? this.whosSlug,
    missavPath: missavPath ?? this.missavPath,
    missavRank: missavRank ?? this.missavRank,
    recommended: recommended ?? this.recommended,
    filmsSyncedAt: filmsSyncedAt ?? this.filmsSyncedAt,
    enrichedAt: enrichedAt ?? this.enrichedAt,
    rating: rating ?? this.rating,
    exactWorks: exactWorks ?? this.exactWorks,
    about: about ?? this.about,
    whosRank: whosRank ?? this.whosRank,
  );
}

/// 名单显示归一合并（2026-12-20 用户令简繁重复要合并）：库里若还有
/// 简体/繁体/异体同名两行（如波多野结衣无头像、波多野結衣有头像），
/// 名单只出一张卡——有可加载头像者作显示名、作品数相加（约数口径）、
/// 别名并集、来源身份各自保留。库侧合并后此兜底自然无事可做。
List<ActressPerson> mergeActressPersonsByName(List<ActressPerson> persons) {
  final order = <String>[];
  final byKey = <String, ActressPerson>{};
  for (final person in persons) {
    final key = actressNameKey(person.displayName);
    if (key.isEmpty) {
      order.add('');
      byKey['\u0000${order.length}'] = person;
      continue;
    }
    final existing = byKey[key];
    if (existing == null) {
      byKey[key] = person;
      order.add(key);
      continue;
    }
    final winner =
        isLoadableAvatarUrl(existing.avatarUrl) ||
            !isLoadableAvatarUrl(person.avatarUrl)
        ? existing
        : person;
    final loser = identical(winner, existing) ? person : existing;
    final aliases = <String>[];
    final aliasSeen = <String>{winner.displayName};
    for (final candidate in [
      loser.displayName,
      ...winner.aliases,
      ...loser.aliases,
    ]) {
      if (candidate.isNotEmpty && aliasSeen.add(candidate)) {
        aliases.add(candidate);
      }
    }
    int? bestRank(int? a, int? b) =>
        a == null ? b : (b == null || a <= b ? a : b);
    byKey[key] = winner.copyWith(
      aliases: aliases,
      sex: winner.sex.isNotEmpty ? winner.sex : loser.sex,
      avatarUrl: preferLoadableAvatar(winner.avatarUrl, loser.avatarUrl),
      tags: {...winner.tags, ...loser.tags}.toList(),
      worksCount: existing.worksCount + person.worksCount,
      rosterWorks: existing.rosterWorks > person.rosterWorks
          ? existing.rosterWorks
          : person.rosterWorks,
      fromChaoliu: existing.fromChaoliu || person.fromChaoliu,
      fromWhos: existing.fromWhos || person.fromWhos,
      fromMissav: existing.fromMissav || person.fromMissav,
      chaoliuId: winner.chaoliuId.isNotEmpty
          ? winner.chaoliuId
          : loser.chaoliuId,
      whosSlug: winner.whosSlug.isNotEmpty ? winner.whosSlug : loser.whosSlug,
      missavPath: winner.missavPath.isNotEmpty
          ? winner.missavPath
          : loser.missavPath,
      missavRank: bestRank(existing.missavRank, person.missavRank),
      recommended: existing.recommended || person.recommended,
      rating: winner.rating ?? loser.rating,
      exactWorks: existing.exactWorks > person.exactWorks
          ? existing.exactWorks
          : person.exactWorks,
      about: {...loser.about, ...winner.about},
      whosRank: bestRank(existing.whosRank, person.whosRank),
    );
  }
  return [
    for (var i = 0; i < order.length; i++)
      byKey[order[i].isEmpty ? '\u0000${i + 1}' : order[i]]!,
  ];
}

/// 三家名册人物合并规则（写死，测试钉死）：
/// - 命中条件：任一名字变体键相同即同一人；
/// - 显示名优先级：潮流 > whos > MissAV（潮流名字最规范、带别名）；
/// - 别名/标签取并集；头像取优先级最高的非空；性别取第一个非空；
/// - 作品提示取最大值；推荐取或；排行取最好名次；来源身份各自保留；
/// - 评分取第一个非空；精确作品数取最大值；简介并集、已有键优先；
/// - whos 别名并入别名集；whos 排行只由排行阶段写，合并永不碰。
ActressPerson mergeRosterIntoPerson(
  ActressPerson? existing,
  RosterPerson roster,
) {
  final variants = actressNameVariants(roster.name);
  final primary = variants.isEmpty ? roster.name.trim() : variants.first;
  if (existing == null) {
    final aliases = <String>[];
    final aliasKeys = <String>{actressNameKey(primary)};
    for (final candidate in [...variants.skip(1), ...roster.aliases]) {
      if (aliasKeys.add(actressNameKey(candidate))) aliases.add(candidate);
    }
    return ActressPerson(
      displayName: primary,
      aliases: aliases,
      sex: roster.sex,
      avatarUrl: roster.avatarUrl,
      tags: roster.tags,
      rosterWorks: roster.worksHint,
      fromChaoliu: roster.source == ActressRosterSourceId.chaoliu,
      fromWhos: roster.source == ActressRosterSourceId.whos,
      fromMissav: roster.source == ActressRosterSourceId.missav,
      chaoliuId: roster.source == ActressRosterSourceId.chaoliu
          ? roster.sourceId
          : '',
      whosSlug: roster.source == ActressRosterSourceId.whos
          ? roster.sourceId
          : '',
      missavPath: roster.source == ActressRosterSourceId.missav
          ? roster.sourceId
          : '',
      recommended: roster.recommended,
      rating: roster.rating,
      exactWorks: roster.exactWorks,
      about: Map<String, String>.of(roster.about),
    );
  }
  // 显示名：已有名字来自低优先级源、且新名字来自更高优先级源时替换。
  int priority(ActressPerson person) => person.fromChaoliu
      ? 0
      : person.fromWhos
      ? 1
      : 2;
  final incomingPriority = switch (roster.source) {
    ActressRosterSourceId.chaoliu => 0,
    ActressRosterSourceId.whos => 1,
    ActressRosterSourceId.missav => 2,
  };
  final displayName = incomingPriority < priority(existing)
      ? primary
      : existing.displayName;
  // 别名 = 旧显示名 + 旧别名 + 新变体 + whos 别名，排除新显示名自身、按键去重。
  final aliases = <String>[];
  final aliasKeys = <String>{actressNameKey(displayName)};
  for (final candidate in [
    existing.displayName,
    ...existing.aliases,
    ...variants,
    ...roster.aliases,
  ]) {
    if (aliasKeys.add(actressNameKey(candidate))) aliases.add(candidate);
  }
  final tags = <String>{...existing.tags, ...roster.tags}.toList();
  return existing.copyWith(
    displayName: displayName,
    aliases: aliases,
    sex: existing.sex.isNotEmpty ? existing.sex : roster.sex,
    avatarUrl: preferLoadableAvatar(existing.avatarUrl, roster.avatarUrl),
    tags: tags,
    rosterWorks: roster.worksHint > existing.rosterWorks
        ? roster.worksHint
        : existing.rosterWorks,
    rating: existing.rating ?? roster.rating,
    exactWorks: roster.exactWorks > existing.exactWorks
        ? roster.exactWorks
        : existing.exactWorks,
    about: {...roster.about, ...existing.about},
    fromChaoliu:
        existing.fromChaoliu || roster.source == ActressRosterSourceId.chaoliu,
    fromWhos: existing.fromWhos || roster.source == ActressRosterSourceId.whos,
    fromMissav:
        existing.fromMissav || roster.source == ActressRosterSourceId.missav,
    chaoliuId: roster.source == ActressRosterSourceId.chaoliu
        ? roster.sourceId
        : existing.chaoliuId,
    whosSlug: roster.source == ActressRosterSourceId.whos
        ? roster.sourceId
        : existing.whosSlug,
    missavPath: roster.source == ActressRosterSourceId.missav
        ? roster.sourceId
        : existing.missavPath,
    recommended: existing.recommended || roster.recommended,
  );
}

/// 排行榜综合分（名气为主、作品数为辅，榜内口径一致）：
/// - 名气分：排行名次换算，第 1 名 1000 分，每后一名减 1 分，
/// 1000 名开外 0 分；MissAV 名次优先，无 MissAV 名次时用 whos
/// 日榜名次（同一换算尺）；潮流“推荐”加 50 分；
/// - 作品分：显示作品数，封顶 500 分（避免超多产一人压过全部名气分，
/// 同分时再按实际作品数排）；
/// - 总分 = 名气分 + 作品分。
int actressRankScore(ActressPerson person) {
  var fame = 0;
  final rank = person.missavRank ?? person.whosRank;
  if (rank != null && rank >= 1 && rank <= 1000) fame += 1001 - rank;
  if (person.recommended) fame += 50;
  final works = person.displayWorks.clamp(0, 500);
  return fame + works;
}

/// 排行榜比较：综合分高者在前，同分作品多者在前，再同名按名字。
int compareActressRank(ActressPerson a, ActressPerson b) {
  final score = actressRankScore(b).compareTo(actressRankScore(a));
  if (score != 0) return score;
  final works = b.displayWorks.compareTo(a.displayWorks);
  if (works != 0) return works;
  return a.displayName.compareTo(b.displayName);
}

/// 本地库里的一部作品：按（站，归一化番号）去重，无番号按
/// （站，标题）去重——同番号两站各留一条，各算一条可播线路。
/// [coverSource]/[coverDramaId]/[coverUrl] 只供封面解析内部用，
/// 界面绝不显示其中任何一项。
class ActressWork {
  const ActressWork({
    this.id = 0,
    required this.personId,
    required this.codeKey,
    required this.titleKey,
    this.site = '',
    this.sites = const [],
    this.codeDisplay = '',
    this.title = '',
    this.date = '',
    this.coverSource = '',
    this.coverDramaId = '',
    this.coverUrl = '',
    this.fromCrossSite = false,
    this.category = '',
  });

  final int id;
  final int personId;
  final String codeKey;
  final String titleKey;

  /// 该行来自哪站（名册源名或蜘蛛站 id，如 'chaoliu'/'whos'/
  /// 'missav' 或跨站发现的命中站 id）：去重键的一部分。
  /// 旧库行（建表 v2 及以前）没有该列，读出来为空。
  final String site;

  /// 全部播放线路站点来源标记（play_from 去重全集，列表卡
  /// 标题标来源用）；空时退 [site] 单值。
  final List<String> sites;

  final String codeDisplay;
  final String title;
  final String date;
  final String coverSource;
  final String coverDramaId;
  final String coverUrl;
  final bool fromCrossSite;

  /// 入库时记下的列表分类（json 的 type_name / 现爬的分类名）：
  /// 空 = 入库时没有分类（名册源作品、旧库行），只在“全部”里显示。
  final String category;

  /// 卡片主标题：真标题 → 真番号 →「未命名作品」，磁力哈
  /// 希串永远不许当标题（见 [magnetSafeDisplayTitle]）。
  String get displayTitle => magnetSafeDisplayTitle(title, codeDisplay);

  /// 卡片副标题：日期 + 番号（标题已是番号时只剩日期）。
  String get displaySubtitle {
    final parts = <String>[];
    if (date.isNotEmpty) parts.add(date);
    if (title.isNotEmpty && codeDisplay.isNotEmpty) parts.add(codeDisplay);
    return parts.join(' · ');
  }

  bool get hasCover =>
      coverSource.isNotEmpty && coverDramaId.isNotEmpty && coverUrl.isNotEmpty;

  /// 播放用番号：优先归一化番号对应的显示形，其次从标题里现取。
  String get playCode => codeDisplay;

  ActressWork copyWith({
    int? id,
    int? personId,
    String? codeKey,
    String? titleKey,
    String? site,
    List<String>? sites,
    String? codeDisplay,
    String? title,
    String? date,
    String? coverSource,
    String? coverDramaId,
    String? coverUrl,
    bool? fromCrossSite,
    String? category,
  }) => ActressWork(
    id: id ?? this.id,
    personId: personId ?? this.personId,
    codeKey: codeKey ?? this.codeKey,
    titleKey: titleKey ?? this.titleKey,
    site: site ?? this.site,
    sites: sites ?? this.sites,
    codeDisplay: codeDisplay ?? this.codeDisplay,
    title: title ?? this.title,
    date: date ?? this.date,
    coverSource: coverSource ?? this.coverSource,
    coverDramaId: coverDramaId ?? this.coverDramaId,
    coverUrl: coverUrl ?? this.coverUrl,
    fromCrossSite: fromCrossSite ?? this.fromCrossSite,
    category: category ?? this.category,
  );
}

/// 视频库（内部工作库，.sql 导入落成）的一条视频：videos / video_category
/// 行的合并输入。vodId 是 videos 主键；playUrl 是去掉了 `正片$`
/// 前缀的直链地址（m3u8_url 与 vod_play_url 两列同值）；category
/// 是 video_category.main_category（条目的分类，空就留空）；
/// actressName 为空时不写 video_actress（whos 条目本来就没女优名）。
typedef VideoLibraryEntry = ({
  String vodId,
  String title,
  String picUrl,
  String playUrl,
  String remarks,
  String pubdate,
  String area,
  String year,
  String content,
  String playFrom,
  String typeName,
  String category,
  String actressName,
});

/// 视频库合并规则的判定结果（纯函数，供测试与实现共用）：
/// skip = 同 vod_id 且播放地址相同，不动；update = 同 vod_id 但
/// 播放地址不同，只换播放地址（标题/封面只在新值非空时才换，
/// 分类不动）；insert = 新 vod_id，插 videos + video_category。
enum VideoLibraryMergeAction { skip, update, insert }

/// 视频库 vod_id 归一化：小写番号（库里 vod_id 是小写、带横杠）。
/// 只做小写 + 横杠还原 + FC2 归一：whos 卡片的 'fc2ppv-1234567'
/// 归成库里 的 'fc2-ppv-1234567'；归一化后无横杠的 'ssis123'
/// 还原成 'ssis-123'（字母段 + 数字段之间补横杠）；已带横杠的
/// 原样。不去前导零——库里 'mmym-032' 这类就是带零的，去零反而
/// 对不上已有行。
String videoLibraryVodId(String code) {
  final raw = code.trim().toLowerCase();
  if (raw.isEmpty) return '';
  // FC2：fc2ppv-1234567 / fc2ppv1234567 → fc2-ppv-1234567。
  final fc2 = RegExp(r'^fc2[-_]?ppv[-_]?(\d{5,7})$').firstMatch(raw);
  if (fc2 != null) return 'fc2-ppv-${fc2.group(1)}';
  // 已带横杠（ssis-123）：原样。
  if (raw.contains('-')) return raw;
  // 归一化后无横杠（ssis123）：字母段 + 数字段之间补横杠。
  final m = RegExp(r'^([a-z]+)(\d+)$').firstMatch(raw);
  if (m != null) return '${m.group(1)}-${m.group(2)}';
  return raw;
}

/// 名册补新人时 actresses.cate_id 的拼法：来源前缀 + 来源 id。
/// whos 用 'whos:' + slug、mjv（潮流）用 'mjv:' + chaoliuId、
/// MissAV 用 'missav:' + 人物相对路径。原库 29237 行的 cate_id
/// 就是名字本身（无前缀），新补的行用前缀区分来源。
String rosterVideoLibraryCateId(ActressRosterSourceId source, String sourceId) {
  final prefix = switch (source) {
    ActressRosterSourceId.whos => 'whos:',
    ActressRosterSourceId.chaoliu => 'mjv:',
    ActressRosterSourceId.missav => 'missav:',
  };
  return '$prefix$sourceId';
}

VideoLibraryMergeAction videoLibraryMergeAction(
  String? existingPlayUrl,
  String newPlayUrl,
) {
  if (existingPlayUrl == null) return VideoLibraryMergeAction.insert;
  if (newPlayUrl.isEmpty) return VideoLibraryMergeAction.skip;
  if (existingPlayUrl == newPlayUrl) return VideoLibraryMergeAction.skip;
  return VideoLibraryMergeAction.update;
}
