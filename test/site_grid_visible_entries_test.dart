import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/widgets/site_grid_dialog.dart';

void main() {
  const entries = <SiteGridEntry>[
    (
      id: 'builtin1',
      name: '内置站',
      zone: SiteGridZone.builtin,
      group: SiteGridGroup.film,
    ),
    (
      id: 'import1',
      name: '导入站',
      zone: SiteGridZone.import,
      group: SiteGridGroup.video,
    ),
    (
      id: 'adult1',
      name: '成人站',
      zone: SiteGridZone.import,
      group: SiteGridGroup.adultFilmPy,
    ),
    (
      id: 'adult2',
      name: '🔞成人站二',
      zone: SiteGridZone.plugin,
      group: SiteGridGroup.video,
    ),
    (
      id: 'plugin1',
      name: '扩展站',
      zone: SiteGridZone.plugin,
      group: SiteGridGroup.video,
    ),
  ];

  test('全区内置照常显示：内置条目进站点列表', () {
    final visible = visibleSiteGridEntries(entries, adultEnabled: true);
    expect(visible.map((e) => e.id), [
      'builtin1',
      'import1',
      'adult1',
      'adult2',
      'plugin1',
    ]);
  });

  test('没开18不显示成人站点，开了才显示', () {
    final off = visibleSiteGridEntries(entries, adultEnabled: false);
    expect(off.map((e) => e.id), ['builtin1', 'import1', 'plugin1']);
    final on = visibleSiteGridEntries(entries, adultEnabled: true);
    expect(on.map((e) => e.id), containsAll(['adult1', 'adult2']));
  });
}
