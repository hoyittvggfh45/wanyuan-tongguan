import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/actress_profile_info.dart';

void main() {
  final now = DateTime(2026, 12, 18);

  test('全资料：年龄出道身高三围一行', () {
    final line = actressProfileInfoLine(
      {'生日': '1998-03-02', '出道': '2017', '身高': '165cm', '三围': '88-58-85'},
      now: now,
    );
    expect(line, '28岁 · 2017年出道 · 165cm · 三围 88-58-85');
  });

  test('只有出道年与三围（MissAV 实况）只显有的', () {
    final line = actressProfileInfoLine(
      {'出道': '2007', '三围': '39H - 24 - 35'},
      now: now,
    );
    expect(line, '2007年出道 · 三围 39H - 24 - 35');
  });

  test('全缺整行空，不编造', () {
    expect(actressProfileInfoLine(const {}, now: now), '');
    expect(actressProfileInfoLine({'主页': 'https://x.com/a'}, now: now), '');
  });

  test('生日未到今年生日年龄减一，不合理年龄不显', () {
    expect(actressAgeFromBirth('2000-12-25', now: now), 25);
    expect(actressAgeFromBirth('2020-01-01', now: now), isNull);
    expect(actressAgeFromBirth('不详', now: now), isNull);
  });

  test('库行资料列归一进 about，空列不产生条目', () {
    final about = actressProfileAboutFromRow({
      'debut_year': '2011',
      'measurements': '33E - 22 - 32',
      'height': '',
      'birth': null,
    });
    expect(about, {'出道': '2011', '三围': '33E - 22 - 32'});
  });
}
