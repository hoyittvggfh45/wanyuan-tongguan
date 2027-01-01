import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/musick_lx_seed.dart';

/// MusicK 内置墨澜洛雪音源播种决策（2026-12-26 用户
/// 上传墨澜聚合音源 v2.5.0 令内置）：缺失导入、旧版
/// 替换、同版/更新版不动（不降级、不强开已停用）。
void main() {
  MusicKLxScriptEntry entry(
    String name,
    String version, {
    bool enabled = true,
  }) => MusicKLxScriptEntry(
    id: 'id-$name-$version',
    name: name,
    version: version,
    enabled: enabled,
  );

  test('版本比较：数字段逐段比，v 前缀等同', () {
    expect(compareLxVersions('2.5.0', '2.5.0'), 0);
    expect(compareLxVersions('v2.5.0', '2.5.0'), 0);
    expect(compareLxVersions('2.4.9', '2.5.0'), lessThan(0));
    expect(compareLxVersions('2.10.0', '2.5.0'), greaterThan(0));
    expect(compareLxVersions('', '2.5.0'), lessThan(0));
  });

  test('播种动作：缺失导入、旧版替换、新版不动', () {
    expect(musicKLxSeedAction(const []), MusicKLxSeedAction.import);
    expect(
      musicKLxSeedAction([entry('别的音源', '9.9.9')]),
      MusicKLxSeedAction.import,
    );
    expect(
      musicKLxSeedAction([entry(kBuiltinLxScriptName, '2.4.0')]),
      MusicKLxSeedAction.replace,
    );
    expect(
      musicKLxSeedAction([entry(kBuiltinLxScriptName, '2.5.0')]),
      MusicKLxSeedAction.none,
    );
    // 用户手动导入了更新版：不降级。
    expect(
      musicKLxSeedAction([entry(kBuiltinLxScriptName, '2.6.0')]),
      MusicKLxSeedAction.none,
    );
    // 同版但已停用：尊重用户，不强开不重导。
    expect(
      musicKLxSeedAction([
        entry(kBuiltinLxScriptName, '2.5.0', enabled: false),
      ]),
      MusicKLxSeedAction.none,
    );
    // 多条同名取最高版本判。
    expect(
      musicKLxSeedAction([
        entry(kBuiltinLxScriptName, '2.4.0'),
        entry(kBuiltinLxScriptName, '2.5.0'),
      ]),
      MusicKLxSeedAction.none,
    );
  });

  test('后端脚本列表解析：直裹与 data 包裹', () {
    final direct = parseMusicKLxScripts({
      'scripts': [
        {'id': 'a', 'name': '墨澜聚合音源', 'version': '2.5.0', 'enabled': true},
        {'id': 'b', 'name': '旧源', 'version': '1.0', 'enabled': false},
      ],
    });
    expect(direct.length, 2);
    expect(direct.first.name, kBuiltinLxScriptName);
    expect(direct.last.enabled, isFalse);
    final wrapped = parseMusicKLxScripts({
      'data': {
        'scripts': [
          {'id': 'a', 'name': 'x', 'version': '1'},
        ],
      },
    });
    expect(wrapped.single.enabled, isTrue);
    expect(parseMusicKLxScripts(null), isEmpty);
    expect(parseMusicKLxScripts({'scripts': 'nope'}), isEmpty);
  });
}
