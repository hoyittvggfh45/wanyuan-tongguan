import 'dart:math' as math;

import 'whalefall_ad_filter.dart';

export 'whalefall_ad_filter.dart' show AdCleanStrength;

/// m3u8 智能去广告算法（fixAdM3u8Ai）的 Dart 等价移植。
///
/// 来源：drpy 生态 fixAdM3u8Ai，鸿蒙侧交接资产
/// `assets/qjs/fixad_m3u8.js`（544 行，DS 宿主适配版）逐行移植——
/// 四级流水（URL 差异检测 → 逐段时长指纹 → #EXT-X-DISCONTINUITY
/// 孤岛严格模式 → SSAI 后备）、直播守卫、指纹表、统计口径全部原样，
/// 只有宿主面换成 Dart：原版的同步 `req(url, {headers})` 换成异步
/// [FixAdFetcher]（回包形状同构：状态码 + 响应头 + 正文文本），
/// `new URL(u, base)` 换成 [Uri.resolve]，`console.log` 收集进
/// 结果的 logs。JS 语义易错点（整数键对象的升序枚举、splice 的
/// 钳制、parseFloat 的前缀解析、toFixed(5) 的字符串指纹键）在
/// 各自位置注了口径，移植正确性由 test/fixad_m3u8_test.dart 里
/// 与 node 金标准逐字对齐的夹具期望值把守（见交卷报告）。

/// 一次取回：状态码、响应头（键小写、取首值）、正文文本。
typedef FixAdFetchResponse = ({
int statusCode,
Map<String, String> headers,
String body,
});

/// 取数口：[followRedirects] 为 false 时不跟随跳转（URL 差异级
/// 的 302 探针要读 Location 头本身，跟随了就读不到）。
typedef FixAdFetcher =
Future<FixAdFetchResponse> Function(
String url,
Map<String, String> headers, {
required bool followRedirects,
});

/// 清洗结果：清洗（或原样）的清单文本 + 头尾对比统计（被删的
/// ts 分段数与总秒数，宿主 toast/日志感知用）+ 算法日志。
typedef FixAdCleanResult = ({
String text,
int removedTs,
double removedSec,
List<String> logs,
});

/// JS parseFloat 的前缀解析：跳过前导空白，取最长的合法数字前缀
/// （符号/整数/小数/指数），取不到回 null（对应 NaN）。
double? jsParseFloat(String raw) {
final match = RegExp(
r'^\s*[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?',
).firstMatch(raw);
if (match == null) return null;
return double.tryParse(match.group(0)!.trim());
}

double _parseOr0(String raw) => jsParseFloat(raw)?? 0;

/// JS 数字转字符串（日志用）：整数不带小数点。
String _jsNum(double v) {
if (v == v.truncateToDouble() && v.abs() < 1e15) {
return v.toInt().toString();
}
return v.toString();
}

/// `new URL(u, base).href` 的等价物：解析失败回原串（与 JS 侧
/// urljoin 的 try/catch 同口径）。
String fixAdUrlJoin(String base, String u) {
try {
final b = Uri.parse(base);
if (!b.hasScheme) return u;
return b.resolve(u).toString();
} catch (_) {
return u;
}
}

/// 两串的最长公共前缀长度（按 UTF-16 码元，与 JS 逐字比较同口径）。
int _commonPrefix(String s1, String s2) {
final n = math.min(s1.length, s2.length);
var i = 0;
while (i < n && s1.codeUnitAt(i) == s2.codeUnitAt(i)) {
i++;
}
return i;
}

String _reverseString(String s) => s.split('').reversed.join();

/// JS Array.splice 的钳制语义：起点与个数越界都夹回合法范围。
void _jsSplice(List<String> list, int start, int deleteCount) {
var s = start;
if (s < 0) s = math.max(list.length + s, 0);
if (s > list.length) s = list.length;
var c = deleteCount;
if (c < 0) c = 0;
if (s + c > list.length) c = list.length - s;
if (c > 0) list.removeRange(s, s + c);
}

/// 头尾对比统计（宿主 toast 感知口径）：非 # 行数 = ts 条数，
/// #EXTINF 时长求和。与 JS _fixStat 逐行同义（空行不计 ts）。
({int ts, double dur}) _fixStat(List<String> arr) {
var ts = 0;
var dur = 0.0;
for (final l in arr) {
if (l.isNotEmpty &&!l.startsWith('#')) {
ts++;
} else if (l.startsWith('#EXTINF')) {
dur += _parseOr0(l.substring(8));
}
}
return (ts: ts, dur: dur);
}

/// 内置指纹表（与 JS 资产 adTime 逐字一致，想改判定只能改这里
/// 随版本重打包——无远程下发、无用户可编辑规则，与 DS 同口径）。
const List<String> _adTime = ['6|150.56000', '5|107.88000', '5|117.86700'];

bool _findAdTime(double t, int n) {
final tstr = '${t.toStringAsFixed(5)}00000';
for (final entry in _adTime) {
final dd = entry.split('|');
if (n == int.parse(dd[0]) && tstr.startsWith(dd[1])) return true;
}
return false;
}

/// fixAdM3u8Ai 本体。[url] 为点播清单直链，[headers] 为取流请求头
/// （可空表）。任何一步抛错都往外抛——宿主（网关服务）接住后走
/// 302 透传降级，去广告永不阻断播放。
Future<FixAdCleanResult> fixAdM3u8Ai(
String url,
Map<String, String> headers, {
required FixAdFetcher fetch,
AdCleanStrength strength = AdCleanStrength.standard,
}) async {
final logs = <String>[];
var m3u8Url = url;

Future<String> reqContent(String u, {required bool followRedirects}) async {
// 取清单失败重试一次再抛：慢/抖 CDN 单次超时就整级降级
// 透传、广告原样播（2026-12-22 用户截图 ADN-424 lsp 线
// 片头贴片没跳过，算法本体对该清单形态实测能删 9 段）。
try {
final res = await fetch(u, headers, followRedirects: followRedirects);
return res.body;
} catch (_) {
final res = await fetch(u, headers, followRedirects: followRedirects);
return res.body;
}
}

var m3u8 = await reqContent(m3u8Url, followRedirects: true);
// 前置守卫：仅拦「非 m3u8 内容」（php 中转误判/拉取失败错误页）。
// master playlist（无 #EXTINF）不在此拦截——走嵌套跟进+绝对化。
if (!m3u8.contains('#EXTM3U')) {
logs.add('fixad: 非 m3u8 内容，原样返回');
return (text: m3u8, removedTs: 0, removedSec: 0.0, logs: logs);
}
m3u8 = m3u8.replaceAll(RegExp(r'\n+'), '\n');
final lines = m3u8.trim().split('\n');
String? lastUrl;
for (final line in lines) {
if (line.length >= 5 &&!line.startsWith('#')) lastUrl = line;
}
if (lastUrl!= null && lastUrl.contains('.m3u8') && lastUrl!= m3u8Url) {
m3u8Url = fixAdUrlJoin(m3u8Url, lastUrl);
logs.add('嵌套的m3u8_url:$m3u8Url');
m3u8 = await reqContent(m3u8Url, followRedirects: true);
}
m3u8 = m3u8
.trim()
.split('\n')
.map(
(it) => it.startsWith('#')
? it
: (it.startsWith('http')? it: fixAdUrlJoin(m3u8Url, it)),
)
.join('\n');
final sw = Stopwatch()..start();
var s = m3u8.trim().split('\n').where((it) => it.trim().isNotEmpty).join('\n');
// URI 绝对化必须全量（g）：多段加密（SSAI 正片/广告交替）清单有
// 多个 EXT-X-KEY/EXT-X-MAP 的 URI，只绝对化第一个会让后续段 KEY
// 相对 path 挂在代理地址上 404。
s = s.replaceAllMapped(
RegExp(r'URI="(?!http)([^"]+)"'),
(m) => 'URI="${fixAdUrlJoin(m3u8Url, m.group(1)!)}"',
);
m3u8 = s;
// 电视守卫：媒体清单（有 EXTINF）且无 #EXT-X-ENDLIST = 滚动窗口
// 电视——原样返回（绝对化后的文本），不清洗不统计。
if (s.contains('#EXTINF') &&!s.contains('#EXT-X-ENDLIST')) {
logs.add('fixad: 电视清单（无 ENDLIST），原样返回');
return (text: m3u8, removedTs: 0, removedSec: 0.0, logs: logs);
}
var ss = s.split('\n');
final statOrig = _fixStat(ss);

// 鲸落式智能去广告五级流水前置（2026-12-30 用户令移植替换：
// 标记/少数派URL/EXTINF精度/帧率指纹/DISCONTINUITY短块，
// 自写重实现见 whalefall_ad_filter.dart）；其后现行四级
// （URL差异/时长指纹/拼接块/SSAI后备）继续跑，带头清洗与
// 直播守卫保留。强度由设置控制，误杀可降档或关总开关。
final whale = whalefallPurify(s, strength: strength);
logs.addAll(whale.logs);
if (whale.removedTs > 0) {
ss = whale.text.split('\n').where((it) => it.trim().isNotEmpty).toList();
}

// 记录鲸落级后长度，作为是否触发终极去广后备逻辑的凭证
final ssOriginalLen = ss.length;

final urls = <String>[];
for (var i = 0; i < ss.length && urls.length < 30; i++) {
final item = ss[i];
if (!item.startsWith('#')) urls.add(item);
}

// --- 哈希命名白名单检测 ---
var isHashNamed = urls.isNotEmpty;
for (var i = 0; i < math.min(urls.length, 10); i++) {
final urlPath = urls[i].split('?')[0];
final parts = urlPath.split('/');
final filename = parts.isEmpty? '': parts[parts.length - 1];
if (filename.length!= 35 ||
!filename.endsWith('.ts') ||
!RegExp(r'^[a-f0-9]+\.ts$').hasMatch(filename)) {
isHashNamed = false;
break;
}
}

var adUrls = <String>[];
var tl = 0.0; // URL 差异级累计的广告秒数（后段复用为条数判定）

// 鲸落级已删到广告时标准/保守档整段跳过旧四级（URL差异级在
// 广告块已摘除的清单上会把正片头段误判，8k截图型实测多删）；
// 强力档全叠补漏。鲸落级没删到时旧四级照跑兜底。
final whaleDone = whale.removedTs > 0 && strength != AdCleanStrength.aggressive;
if (!isHashNamed && !whaleDone) {
// 按目录基址分组，取最大组的首条为正片基准串 firststr。
String? firststr;
{
final groups = <String, List<String>>{};
for (final u in urls) {
final li = u.lastIndexOf('/');
final base = u.lastIndexOf('://') == li - 1
? u
: u.substring(0, li + 1);
(groups[base]??= []).add(u);
}
// JS Object.values 是插入序，sort 按长度降序且稳定——Dart 的
// List.sort 不稳定，用下标装饰保稳定。
final values = groups.values.toList();
final decorated = [
for (var i = 0; i < values.length; i++) (i, values[i]),
];
decorated.sort((a, b) {
final c = b.$2.length.compareTo(a.$2.length);
return c!= 0? c: a.$1.compareTo(b.$1);
});
if (decorated.isNotEmpty && decorated.first.$2.isNotEmpty) {
firststr = decorated.first.$2[0];
}
}
if (firststr!= null) {
logs.add('firststr:$firststr');
final firststrlen = firststr.length;
final ml = (ss.length / 2).round().toString().length;
final maxlCounts = <int, int>{};
var maxc = 0;
final minl = firststr.lastIndexOf('/') + 1;
for (final x in ss.reversed) {
if (x.startsWith('#')) continue;
final k = _commonPrefix(
_reverseString(firststr),
_reverseString(x),
);
var currentMaxl = _commonPrefix(firststr, x);
if (currentMaxl < minl) currentMaxl = minl;
maxlCounts[currentMaxl] = (maxlCounts[currentMaxl]?? 0) + 1;
maxc++;
if (firststrlen - currentMaxl <= ml + k || maxc > 10) break;
}
// JS Object.entries 对整数键按数值升序枚举；reduce 无初值、
// 平局取后者——逐字照搬。
final sortedKeys = maxlCounts.keys.toList()..sort();
var maxl = sortedKeys.first;
var bestCount = maxlCounts[maxl]!;
for (final key in sortedKeys.skip(1)) {
final c = maxlCounts[key]!;
if (!(bestCount > c)) {
maxl = key;
bestCount = c;
}
}
if (maxl - minl > 6) maxl--;
logs.add('maxl：$maxl');

var t1 = 0.0;
var n1 = 0;
var l1 = 0;
var l2 = 0;
for (var i = 0; i < ss.length; i++) {
final item = ss[i];
if (item.startsWith('#EXTINF')) {
t1 += _parseOr0(item.substring(8));
n1 += 2;
}
if (item.startsWith('#')) continue;
if (_commonPrefix(firststr, item) < maxl) {
l1 += 2;
l2 = i;
} else {
if (n1 == (l1 + 2) && t1 < 40 && l1 > 2) {
for (var i1 = 0; i1 < l1; i1 += 2) {
tl += _parseOr0(ss[l2 - i1 - 1].substring(8));
adUrls.add(ss[l2 - i1]);
}
_jsSplice(ss, l2 - l1 + 1, l1);
i = l2 - l1;
}
t1 = 0;
l1 = 0;
n1 = 0;
l2 = 0;
}
}
if (n1 == l1 && t1 < 40 && l1 > 2) {
for (var i1 = 0; i1 < n1; i1 += 2) {
tl += _parseOr0(ss[l2 - i1 - 1].substring(8));
adUrls.add(ss[l2 - i1]);
}
_jsSplice(ss, l2 - l1 + 1, l1);
}
if (tl > 120) {
ss = m3u8.split('\n');
adUrls = [];
tl = 0;
}
if (tl > 0) {
// 302 探针：广告首段若跳转回正片同源地址，说明差异判定误伤，
// 整级回滚。读不到 Location（跟随关）即按未命中处理。
// 探针取不到（被墙/超时）不许拖垮整级清洗：按未命中处理。
({int statusCode, Map<String, String> headers, String body})? data;
try {
// 探针只为防误伤，慢CDN(8k的dadi系实测取清单约7s)不许
// 把探针等成整级超时降级透传：5s未回按未命中处理。
data = await fetch(adUrls[0], headers, followRedirects: false)
.timeout(const Duration(seconds: 5));
} catch (_) {
data = null;
}
String? sLoc;
for (final entry in (data?.headers ?? const <String, String>{}).entries) {
if (entry.key.toLowerCase() == 'location') {
sLoc = entry.value;
break;
}
}
if (sLoc!= null && _commonPrefix(firststr, sLoc) >= maxl) {
ss = m3u8.split('\n');
adUrls = [];
tl = 0;
}
}
logs.add('差异广告总时间：${_jsNum(tl)}秒');
}
} else {
logs.add('跳过URL差异型广告检测（匹配哈希命名白名单）');
}

logs.add('处理的m3u8地址:$m3u8Url');
logs.add('----广告地址----');
logs.add(adUrls.toString());
var adCount = adUrls.length;

if (adCount < 1 && !whaleDone) {
logs.add('----处理时间广告----');
ss = _durationStage(ss, logs);
}

// 8k影库类同目录拼接贴片（2026-12-21 用户截图：081326-100
// 的8k线路开头棋牌广告）：广告段与正片同host同目录顺序命名，
// URL差异级认不出；时长整数/段数≥5时严格孤岛与SSAI尾碎片
// 两级也认不出。补拼接块级：DISCONTINUITY切出的少数派短块、
// 无断点时与正片主导时长不同的片头时长段、广告路径标记段。
if (!whaleDone) ss = _splicedAdStage(ss, logs);

// ：前置逻辑未剔除任何广告时触发
if (!whaleDone && ss.length == ssOriginalLen) {
ss = _fallbackStage(ss, logs);
}

// 总安全闸（鲸落口径）：全流水删段超半数视为误杀，整单回
// 原清单，宁可带广告播不许删掉正片。
if (statOrig.ts > 0 && _fixStat(ss).ts < statOrig.ts * 0.5) {
logs.add('fixad-safety: 删段过半，回原清单');
return (text: m3u8, removedTs: 0, removedSec: 0.0, logs: logs);
}
final outText = ss.join('\n');
final statNew = _fixStat(ss);
final removedTs = math.max(0, statOrig.ts - statNew.ts);
final removedSec =
(math.max(0.0, statOrig.dur - statNew.dur) * 10).round() / 10;
logs.add('处理耗时：${sw.elapsedMilliseconds}');
return (
text: outText,
removedTs: removedTs,
removedSec: removedSec,
logs: logs,
);
}

/// 逐段时长指纹级（JS 原版「处理时间广告」段的逐行移植）。
/// 以 #EXT-X-* 行（DISCONTINUITY/ENDLIST 等）为块界：块内分段的
/// 时长串指纹（'3'/'6' 计数、加权和与内置指纹表比对）判定广告块，
/// 命中先攒进 itemdata，最后由 printMinTimeData 按「最稀有时长组」
/// 统一删除。与 JS 的变量生命周期逐项对应（t2 在原版中恒为 0，
/// 照原样保留参与运算）。
List<String> _durationStage(List<String> ss, List<String> logs) {
final itemdata = <({int position, int quantity, String time, int type})>[];
var nt0 = 0;
var nt1 = 0;
var nt2 = 0;

void addData(int position, int quantity, String time, int type) {
itemdata.add((
position: position,
quantity: quantity,
time: time,
type: type,
));
}

int count3(String str) {
var count = 0;
for (var i = 0; i < str.length; i++) {
if (str[i] == '3' || str[i] == '6') count++;
}
return count;
}

void printMinTimeData() {
final countMap = <String, int>{};
var minTimeCount = 4;
final minTimeData = <({int position, int quantity, String time, int type})>[];
for (final item in itemdata) {
countMap[item.time] = (countMap[item.time]?? 0) + 1;
}
countMap.forEach((time, count) {
if (count <= minTimeCount) {
minTimeCount = count;
for (final item in itemdata) {
if (item.time == time &&
!minTimeData.any(
(existing) => existing.position == item.position,
)) {
minTimeData.add(item);
}
}
}
});
minTimeData.sort((a, b) => a.position.compareTo(b.position));
for (var k = minTimeData.length - 1; k > -1; k--) {
final k1 = minTimeData[k].position;
final n = minTimeData[k].quantity;
final t = minTimeData[k].time;
if (n < 20) {
logs.add('已删除 -> 位置：$k1 数量：$n 时间：$t');
_jsSplice(ss, k1, 2 * n + 1);
}
}
}

var k1 = 0;
var n = 0;
var l = 0;
var tt = 0.0;
var t = 0.0;
const t2 = 0.0; // 原版恒 0（只声明未再赋值），照原样参与指纹式
var t4 = 0.0;
var t3 = 0;
var s2 = '';
final segmentRecords =
<({int k1, int n, double t, int l, double tt, double sum})>[];

for (var i = 0; i < ss.length; i++) {
String? item = ss[i];
if (item.startsWith('#EXTINF')) {
final dur = item.substring(8);
n++;
if (n == 1) k1 = i;
if (!s2.contains(dur)) s2 += dur;
l += count3(dur);
final d = _parseOr0(dur);
t3++;
t += d;
t4 += d * (2 * t3 + 1);
tt += d;
i++;
item = i < ss.length? ss[i]: null;
}
if (item!= null && item.startsWith('#EXT-X-')) {
if (n > 0) {
var sum = 0.0;
var idx = 0;
for (var j = k1; j < i; j++) {
if (ss[j].startsWith('#EXTINF')) {
idx++;
sum += _parseOr0(ss[j].substring(8)) * (2 * idx + 1);
}
}
final cur = (k1: k1, n: n, t: t, l: l, t4: t4, t3: t3, tt: tt, sum: sum);
var isAd = false;
if (n >= 3 && l > n * 4 && t < 30) {
isAd = true;
addData(k1, n, t.toStringAsFixed(5), 0);
nt0++;
}
if (_findAdTime(t4, n) || _findAdTime(t4 - t2 * (2 * t3 + 1), n)) {
isAd = true;
addData(k1, n, t.toStringAsFixed(5), 1);
nt1++;
}
if (!isAd) {
var nextN = 0;
var nextT = 0.0;
var nextL = 0;
var nextT4 = 0.0;
var idxNext = cur.n;
var firstDur = 0.0;
var pos = i + 1;
while (pos < ss.length) {
if (ss[pos].startsWith('#EXTINF')) {
final dur = ss[pos].substring(8);
nextN++;
idxNext++;
if (nextN == 1) {
firstDur = _parseOr0(dur);
}
nextL += count3(dur);
final d = _parseOr0(dur);
nextT += d;
nextT4 += d * (2 * idxNext + 1);
pos++;
} else if (ss[pos].startsWith('#EXT-X-')) {
break;
} else {
pos++;
}
}
if (nextN > 0) {
final mergedN = cur.n + nextN;
final mergedT = cur.t + nextT;
final mergedL = cur.l + nextL;
final mergedT4 = cur.t4 + nextT4;
if (mergedN >= 3 && mergedL > mergedN * 4 && mergedT < 30) {
addData(cur.k1, mergedN, mergedT.toStringAsFixed(5), 0);
nt0++;
}
if (_findAdTime(mergedT4, mergedN) ||
_findAdTime(
mergedT4 - firstDur * (2 * (cur.n + 1) + 1),
mergedN,
)) {
addData(cur.k1, mergedN, mergedT.toStringAsFixed(5), 1);
nt1++;
}
}
}
segmentRecords.add((
k1: cur.k1,
n: cur.n,
t: cur.t,
l: cur.l,
tt: cur.tt,
sum: cur.sum,
));
}
t = 0;
n = 0;
l = 0;
t3 = 0;
t4 = 0;
s2 = '';
}
}
if (segmentRecords.length < 10) {
final hasLongSegment = segmentRecords.any((record) => record.t > 120);
if (hasLongSegment) {
final validRecords = segmentRecords.where(
(record) => record.t < 40 && record.n > 2,
);
for (final record in validRecords) {
logs.add(
'自动去时间广告 - 位置：${record.k1} 数量：${record.n} 时间：${record.t}秒 '
"3的数量：${record.l} 进度：${(record.tt / 60).floor()}分钟"
'${(record.tt - (record.tt / 60).floor() * 60).floor()}秒',
);
addData(record.k1, record.n, record.t.toStringAsFixed(5), 2);
nt2++;
}
}
}
if (nt0 > 4) itemdata.removeWhere((item) => item.type == 0);
if (nt1 > 4) itemdata.removeWhere((item) => item.type == 1);
if (nt2 > 4) itemdata.removeWhere((item) => item.type == 2);
printMinTimeData();
return ss;
}

/// 拼接贴片级（8k影库同目录广告）：三道强守卫判定，任一不
/// 满足整级不动——长片（总时长≥240s，2026-12-22截图8k-5609771
/// 总时长293s正片最大块182s旧300/240双门槛全卡住）才判、正片主体须占
/// 大头、被删总量封顶。短视频/等大块/时长天然多变的清单
/// 不误删。
List<String> _splicedAdStage(List<String> ss, List<String> logs) {
({int extinf, int url, double dur})? segAt(int i) {
if (!ss[i].startsWith('#EXTINF')) return null;
for (var j = i + 1; j < ss.length; j++) {
if (ss[j].startsWith('#')) continue;
return (extinf: i, url: j, dur: _parseOr0(ss[i].substring(8)));
}
return null;
}

final segs = <({int extinf, int url, double dur})>[];
for (var i = 0; i < ss.length; i++) {
final s = segAt(i);
if (s != null) segs.add(s);
}
if (segs.length < 20) return ss;
final totalDur = segs.fold<double>(0, (a, s) => a + s.dur);
if (totalDur < 240) return ss;

final drop = <int>{};
void dropSeg(({int extinf, int url, double dur}) s) {
for (var i = s.extinf; i <= s.url; i++) {
drop.add(i);
}
}

// 一、广告路径标记段（guanggao//ads/ 等窄标记，占比封顶）。
final marked = segs.where((s) {
final u = ss[s.url].toLowerCase();
return u.contains('guanggao') ||
u.contains('/ads/') ||
u.contains('/ad/') ||
u.contains('adsegment');
}).toList();
if (marked.isNotEmpty && marked.length <= segs.length ~/ 10) {
for (final s in marked) {
dropSeg(s);
}
logs.add('拼接贴片级：广告路径标记段 ${marked.length} 条');
}

// 二、DISCONTINUITY 少数派短块：正片块须≥180s 且占总时长
// 60%以上；非正片块≤90s 且≤正片块15% 才删（片头/中插
// 贴片），正片被断点切成的大块一律保留。
final discIdx = [
for (var i = 0; i < ss.length; i++)
if (ss[i].startsWith('#EXT-X-DISCONTINUITY')) i,
];
if (discIdx.isNotEmpty && drop.isEmpty) {
final bounds = <int>[0, ...discIdx, ss.length];
final blocks = <({int start, int end, List<int> segIdx, double dur})>[];
for (var b = 0; b + 1 < bounds.length; b++) {
final start = bounds[b];
final end = bounds[b + 1];
final idx = [
for (var k = 0; k < segs.length; k++)
if (segs[k].extinf >= start && segs[k].extinf < end) k,
];
if (idx.isEmpty) continue;
blocks.add((
start: start,
end: end,
segIdx: idx,
dur: idx.fold<double>(0, (a, k) => a + segs[k].dur),
));
}
if (blocks.length >= 2) {
final main = blocks.reduce((a, b) => b.dur > a.dur ? b : a);
if (main.dur >= 180 && main.dur / totalDur >= 0.6) {
for (final block in blocks) {
if (identical(block, main)) continue;
if (block.dur <= 90 && block.dur <= main.dur * 0.15) {
for (final k in block.segIdx) {
dropSeg(segs[k]);
}
logs.add(
'拼接贴片级：断点短块 ${block.segIdx.length} 段 '
'${block.dur.toStringAsFixed(1)}s（正片块 '
'${main.dur.toStringAsFixed(0)}s）',
);
}
}
}
}
}

// 三、无断点片头时长段：正片分段时长高度统一（主导时长占
// ≥85%）时，片头连续异时长段总长>一个正片段且≤60s 的是
// 拼接贴片；正片首段残片通常短于主导时长，不触发。
if (drop.isEmpty) {
final counts = <String, int>{};
for (final s in segs) {
final key = s.dur.toStringAsFixed(3);
counts[key] = (counts[key] ?? 0) + 1;
}
final domEntry = counts.entries.reduce((a, b) => b.value > a.value ? b : a);
final domDur = double.parse(domEntry.key);
if (domEntry.value / segs.length >= 0.85 && domDur > 0) {
var run = 0;
var runDur = 0.0;
while (run < segs.length &&
(segs[run].dur - domDur).abs() > 0.01) {
runDur += segs[run].dur;
run++;
}
if (run > 0 &&
run < segs.length &&
runDur > domDur &&
runDur <= 60) {
for (var k = 0; k < run; k++) {
dropSeg(segs[k]);
}
logs.add(
'拼接贴片级：片头异时长段 $run 段 '
'${runDur.toStringAsFixed(1)}s（正片段 ${domDur}s）',
);
}
}
}

if (drop.isEmpty) return ss;
// 被删段紧邻的断点行一并删，免得留下孤断点；清单头与
// KEY/MAP 不在 drop 内（只删 EXTINF..URL 行），正片加密
// 声明不受影响。
for (final i in discIdx) {
if (drop.contains(i + 1) || drop.contains(i - 1)) drop.add(i);
}
final out = [
for (var i = 0; i < ss.length; i++)
if (!drop.contains(i)) ss[i],
];
// 连续断点折叠、片头孤断点去掉。
final cleaned = <String>[];
for (final line in out) {
if (line.startsWith('#EXT-X-DISCONTINUITY') &&
(cleaned.isEmpty ||
cleaned.last.startsWith('#EXT-X-DISCONTINUITY') ||
!cleaned.any((l) => l.startsWith('#EXTINF')))) {
continue;
}
cleaned.add(line);
}
return cleaned;
}

/// 块内有效行（trim + 去空行），后备两级共用。
List<String> _segLinesOf(String seg) =>
    seg.split('\n').map((l) => l.trim()).where((l) => l.isNotEmpty).toList();

/// 后备去广级（JS 原版「后备去广机制」段的逐行移植）：前置各级
/// 未剔除任何分段时触发——先以 DISCONTINUITY 切块跑孤岛严格三
/// 条件（切片 <5、总时长 <15s、小数第三位非零的帧率指纹），仍
/// 未命中再跑 SSAI 非整数尾部碎片规则。缝合与连续 DISCONTINUITY
/// 折叠与原版同口径（SSAI 级的结果无条件回写，与原版一致）。
List<String> _fallbackStage(List<String> ss, List<String> logs) {
logs.add('----原逻辑未命中任何广告，启动增强型Fallback去广算法(严格模式)----');
final fallbackText = ss.join('\n');
final segments = fallbackText.split('#EXT-X-DISCONTINUITY');
final newSegments = <String>[];
var hitStrictAdCount = 0;


({int numTs, List<String> durStrs, List<double> durations}) scanSeg(
List<String> segLines,
) {
var numTs = 0;
final durStrs = <String>[];
final durations = <double>[];
for (final line in segLines) {
if (line.startsWith('#EXTINF')) {
final dStr = line.substring(8).split(',')[0].trim();
durStrs.add(dStr);
final dVal = jsParseFloat(dStr);
if (dVal!= null) durations.add(dVal);
} else if (line.isNotEmpty &&!line.startsWith('#')) {
numTs++;
}
}
return (numTs: numTs, durStrs: durStrs, durations: durations);
}

List<String> headLinesOf(List<String> segLines) => segLines
.where((l) => l.startsWith('#') &&!l.startsWith('#EXTINF'))
.toList();

for (var idx = 0; idx < segments.length; idx++) {
final segLines = _segLinesOf(segments[idx]);
if (segLines.isEmpty) continue;
final scan = scanSeg(segLines);
if (scan.numTs == 0) {
newSegments.add(segLines.join('\n'));
continue;
}
final totalDur = scan.durations.fold<double>(0, (a, b) => a + b);
var hasWeirdFrac = false;
for (final dStr in scan.durStrs) {
if (dStr.contains('.')) {
final frac = dStr.split('.')[1];
if (frac.length >= 3 && frac[2]!= '0') {
hasWeirdFrac = true;
break;
}
}
}
var isAd = false;
if (scan.numTs < 5 && totalDur < 15.0 && hasWeirdFrac) {
logs.add(
'Fallback严格模式拦截: 同时命中孤岛(${scan.numTs}个)、'
'短时(${totalDur.toStringAsFixed(3)}s)及异常小数精度，判定为广告',
);
isAd = true;
hitStrictAdCount++;
}
if (isAd) {
final headLines = headLinesOf(segLines);
if (headLines.isNotEmpty) {
newSegments.add(headLines.join('\n'));
}
} else {
newSegments.add(segLines.join('\n'));
}
}

if (hitStrictAdCount > 0) {
var stitched = newSegments.join('\n#EXT-X-DISCONTINUITY\n');
stitched = stitched.replaceAll(
RegExp(r'(#EXT-X-DISCONTINUITY\s*){2,}'),
'#EXT-X-DISCONTINUITY\n',
);
return stitched.split('\n');
}

// ：三条件严格模式仍未找到广告，启动基于
// 「非整数尾部碎片」的 SSAI 增强算法
logs.add('----三条件严格模式仍未找到广告，启动基于的 SSAI 增强算法----');
final segmentsRaw = fallbackText.split('#EXT-X-DISCONTINUITY');
final ssaiNewSegments = <String>[];

var targetDuration = 2.0;
final targetMatch = RegExp(
r'#EXT-X-TARGETDURATION:(\d+(?:\.\d+)?)',
).firstMatch(fallbackText);
if (targetMatch!= null) {
targetDuration = double.parse(targetMatch.group(1)!);
}

// 防误删总闸（2026-12-17 广告字幕定根：原 SSAI 规则把等大块
// 逐个判广告、正片删掉大半）：只删少数派短块——块分片数不超过
// 最大块一半、总时长 ≤90 秒，且累计删除不超过全清单 35%。
final blockScans = [
for (final seg in segmentsRaw) scanSeg(_segLinesOf(seg)),
];
final maxBlockTs = blockScans.fold<int>(
0,
(a, b) => b.numTs > a ? b.numTs : a,
);
final totalTs = blockScans.fold<int>(0, (a, b) => a + b.numTs);
var removedTsSoFar = 0;
for (var idx = 0; idx < segmentsRaw.length; idx++) {
final segLines = _segLinesOf(segmentsRaw[idx]);
if (segLines.isEmpty) continue;
final scan = scanSeg(segLines);
if (scan.numTs == 0) {
ssaiNewSegments.add(segLines.join('\n'));
continue;
}
var isAd = false;
final blockDur = scan.durations.fold<double>(0, (a, b) => a + b);
final minorityShort =
scan.numTs * 2 <= maxBlockTs &&
blockDur <= 90 &&
totalTs > 0 &&
(removedTsSoFar + scan.numTs) / totalTs <= 0.35;
final lastDur = scan.durations.isEmpty
? null
: scan.durations[scan.durations.length - 1];
// 尾段时长明显小于 Target Duration
// （容差 0.1s），且绝对排除最后一个区块（正片片尾正常带碎片）
if (minorityShort &&
lastDur!= null &&
lastDur < targetDuration - 0.1 &&
idx!= segmentsRaw.length - 1) {
removedTsSoFar += scan.numTs;
logs.add(
'精准拦截 SSAI 广告区块 -> 切片数: ${scan.numTs} | 尾部暴露残破时长: ${lastDur}s',
);
isAd = true;
}
if (isAd) {
final headLines = headLinesOf(segLines);
if (headLines.isNotEmpty) {
ssaiNewSegments.add(headLines.join('\n'));
}
} else {
ssaiNewSegments.add(segLines.join('\n'));
}
}

var finalM3u8 = ssaiNewSegments.join('\n#EXT-X-DISCONTINUITY\n');
finalM3u8 = finalM3u8.replaceAll(
RegExp(r'(#EXT-X-DISCONTINUITY\s*){2,}'),
'#EXT-X-DISCONTINUITY\n',
);
return finalM3u8.split('\n');
}
