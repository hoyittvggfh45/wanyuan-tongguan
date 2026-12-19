import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/detect_log_report.dart';
import 'package:fqapp/services/source_detect.dart';

void main() {
  test('统一日志逐站记域名与分类列表标题封面取流哪步取不到', () {
    final log = DetectLogReport.build(
      [
        const DetectOutcome(
          siteId: 'a',
          name: '黄果短剧',
          kindLabel: '内置',
          state: DetectState.dead,
          passed: 2,
          total: 4,
          detail: '检测失败：取流空',
          ms: 1200,
          domain: 'hg.example.com',
          failReason: '取流空',
          steps: [
            DetectStep(label: '分类', passed: true, detail: '分类 5', ms: 1),
            DetectStep(label: '列表', passed: true, detail: '列表 20 条', ms: 1),
            DetectStep(
              label: '标题',
              passed: true,
              detail: '样本《某剧》',
              ms: 1,
              counted: false,
            ),
            DetectStep(
              label: '封面',
              passed: false,
              detail: '列表首条封面空（占位）',
              ms: 1,
              counted: false,
            ),
            DetectStep(label: '详情', passed: true, detail: '选集 9 集', ms: 1),
            DetectStep(label: '取流', passed: false, detail: '取流空', ms: 1),
          ],
        ),
        const DetectOutcome(
          siteId: 'b',
          name: '好站',
          kindLabel: '插件市场',
          state: DetectState.ok,
          passed: 4,
          total: 4,
          detail: '取流成功',
          ms: 800,
          domain: 'ok.example.com',
          steps: [
            DetectStep(
              label: '取流',
              passed: true,
              detail: 'https://cdn.example.com/a/b.m3u8?sig=secret',
              ms: 1,
            ),
          ],
        ),
      ],
      version: '2026.12.151',
      at: DateTime(2026, 12, 19, 17, 39),
    );
    expect(log, contains('共 2 站：可用 1'));
    expect(log, contains('失败步聚合：取流空 1'));
    expect(log, contains('黄果短剧|hg.example.com|内置|失效 2/4|取流空'));
    expect(log, contains('分类✓'));
    expect(log, contains('标题✓:样本《某剧》'));
    expect(log, contains('封面✗:列表首条封面空'));
    expect(log, contains('取流✗'));
    // 完整播放地址不进日志，只留域名。
    expect(log, isNot(contains('sig=secret')));
    expect(log, contains('cdn.example.com'));
  });
}
