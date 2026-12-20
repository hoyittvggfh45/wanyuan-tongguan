import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/actress_models.dart';

void main() {
  test('简繁/异体/空格/假名同名归一同键', () {
    expect(actressNameKey('波多野结衣'), actressNameKey('波多野結衣'));
    expect(actressNameKey('波多野 結衣'), actressNameKey('波多野結衣'));
    expect(actressNameKey('浜崎真緒'), actressNameKey('滨崎真绪'));
    expect(actressNameKey('桜空桃'), actressNameKey('櫻空桃'));
    expect(actressNameKey('さとう遙希'), actressNameKey('サトウ遥希'));
    expect(actressNameKey('JULIA'), actressNameKey('Julia'));
    expect(actressNameKey('Hitomi（田中瞳）'), actressNameKey('Hitomi'));
    expect(actressNameKey('波多野結衣'), isNot(actressNameKey('波多野沙耶')));
  });

  test('名单简繁两行合并一张卡有头像者作显示名', () {
    final merged = mergeActressPersonsByName([
      const ActressPerson(
        displayName: '波多野结衣',
        avatarUrl: 'https://v.hersav.me/',
        worksCount: 2978,
      ),
      const ActressPerson(
        displayName: '波多野結衣',
        avatarUrl: 'https://c0.jdbstatic.com/avatars/r2/R2Vg.jpg',
        worksCount: 2950,
      ),
      const ActressPerson(displayName: '素人', worksCount: 179440),
    ]);
    expect(merged.length, 2);
    expect(merged.first.displayName, '波多野結衣');
    expect(merged.first.avatarUrl, contains('jdbstatic'));
    expect(merged.first.worksCount, 2978 + 2950);
    expect(merged.first.aliases, contains('波多野结衣'));
  });
}
