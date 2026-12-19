// 源检测统一日志（2026-12-19 用户令）：「把检测结果统一发给
// 机器人 然后你把结果拿来分析，那个站点什么域名那一步取不到
// 比如视频列表视频分类视频标题视频封面 还有播放取流 统一一个
// 日志发机器人」。
//
// 一轮检测跑完生成一份统一日志：汇总计数 + 逐站一行
// 站名|域名|类型|状态|失败步|分类/列表/标题/封面/详情/取流
// 各步通断与明细。经鉴权通道 POST /api/detect-log 发机器人，
// 服务端落 detect:log 并私发管理员，助手从机器人/服务端拿来
// 分析哪个站哪步取不到。日志不带凭证/Cookie/完整播放地址。

import 'source_detect.dart';

class DetectLogReport {
const DetectLogReport._();

/// 失败步归一：从 failReason/步骤推导卡在哪一步，供分析聚合。
static String failStepOf(DetectOutcome r) {
if (r.state == DetectState.ok) return '无（全通）';
final reason = r.failReason;
for (final key in const [
'结构坏',
'客户端建不出',
'分类空',
'列表空',
'书单空',
'详情空',
'目录空',
'取流空',
'流不可播',
'盾挡未判',
'超时未判',
'未验播放',
]) {
if (reason.contains(key)) return key;
}
for (final s in r.steps) {
if (s.counted &&!s.passed) return '${s.label}取不到';
}
return reason.isEmpty? r.state.label: reason;
}

static String _clean(String text, [int cap = 120]) {
var t = text.replaceAll(RegExp(r'[\r\n|]+'), ' ').trim();
// 播放直链只留域名，完整地址不进日志（防签名链外泄/刷屏）。
t = t.replaceAllMapped(
RegExp(r'https?://([A-Za-z0-9.\-]+)[^\s]*'),
(m) => m.group(1)!,
);
if (t.length > cap) t = '${t.substring(0, cap)}…';
return t;
}

/// 生成统一日志全文。[version] 软件版本，[params] 本轮参数摘要。
static String build(
List<DetectOutcome> results, {
required String version,
String params = '',
DateTime? at,
}) {
final sorted = [...results]
..sort((a, b) {
int rank(DetectState s) => switch (s) {
DetectState.dead => 0,
DetectState.none => 1,
DetectState.part => 2,
DetectState.ok => 3,
};
final d = rank(a.state).compareTo(rank(b.state));
return d!= 0? d: a.name.compareTo(b.name);
});
int count(DetectState s) => results.where((r) => r.state == s).length;
final when = (at?? DateTime.now()).toString().substring(0, 19);
final buf = StringBuffer()
..writeln('$when 版本 $version')
..writeln(
'共 ${results.length} 站：可用 ${count(DetectState.ok)} '
'部分 ${count(DetectState.part)} 失效 ${count(DetectState.dead)} '
'无法判定 ${count(DetectState.none)}',
);
if (params.isNotEmpty) buf.writeln('参数：$params');
// 失败步聚合，分析先看大盘卡在哪步。
final byStep = <String, int>{};
for (final r in results) {
if (r.state == DetectState.ok) continue;
byStep.update(failStepOf(r), (v) => v + 1, ifAbsent: () => 1);
}
if (byStep.isNotEmpty) {
final agg = byStep.entries.toList()
..sort((a, b) => b.value.compareTo(a.value));
buf.writeln(
'失败步聚合：${agg.map((e) => '${e.key} ${e.value}').join(' · ')}',
);
}
buf.writeln('--- 逐站（站名|域名|类型|状态|失败步|各步明细）---');
for (final r in sorted) {
final steps = r.steps
.map((s) => '${s.label}${s.passed? '✓': '✗'}:${_clean(s.detail, 80)}')
.join('；');
buf.writeln(
'${_clean(r.name, 40)}|${r.domain.isEmpty? '域名未知': r.domain}'
'|${r.kindLabel}|${r.state.label} ${r.passed}/${r.total}'
'|${failStepOf(r)}|${steps.isEmpty? _clean(r.detail): steps}'
'|${r.ms}ms',
);
}
return buf.toString();
}
}
