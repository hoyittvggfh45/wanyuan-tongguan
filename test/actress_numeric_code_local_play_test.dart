// 有标题有站点标注却显示无播放链接（2026-12-21 用户截图令）：
// 日本无码 Pacopacomama 纯数字日期番号（090520-100）库里有
// 8k 线路，卡上标「有资源 8k影库」，点卡却报暂时取不到播放
// 地址。定根：番号提取只认字母+数字，纯数字日期番号提不出，
// 点卡落站源形态拿 whoslocal: 合成 id 问蜘蛛必抛错；仓库
// detail 也不认本地条目。修：数字日期番号认作番号、本地条
// 目点卡用 vod_id 原样开统一详情、仓库 detail 认本地条目
// 回库里直链（封面预览同路）。
// 黄色仓库同病（2026-12-21 用户截图令「很多标有黄色仓库的
// 都是这样 没有地址 赶紧修复看看是不是数据库出问题了」）：
// 无码中文字幕前三部 010113-504/050115-193/051416-162 库
// 里 hsck 线路全是 http 直链（hsck 共 296286 条无一空地址），
// 数据库没问题，同样是纯数字番号点卡落站源形态取不到。
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/actress_adapter_repository.dart';
import 'package:fqapp/actress/javdb_view.dart';
import 'package:fqapp/actress/whos_fallback.dart';
import 'package:fqapp/actress/whos_local_library.dart';

void main() {
  const work = WhosLocalWork(
    id: '090520-100',
    title: 'Pacopacomama  090520_100 美熟女',
    code: '090520-100',
    playUrl: 'https://example.com/20261216/x/index.m3u8',
    playFroms: ['8k影库'],
  );

  test('纯数字日期番号认作番号', () {
    final drama = whosLocalToDrama(work, source: nvkuSourceId);
    expect(drama.sourceLabel, '8k影库');
    expect(actressCodeOfDrama(drama), '090520-100');
    expect(isActressWorkDrama(drama), isTrue);
  });

  test('仓库详情认本地条目回库里直链不问蜘蛛', () async {
    final repo = XiuxianAppRepository(
      localLibrary: WhosLocalLibrary.fromWorks([work]),
    );
    final drama = whosLocalToDrama(work, source: nvkuSourceId);
    final detail = await repo.detail(drama);
    expect(detail.episodes, hasLength(1));
    expect(detail.episodes.first.id, work.playUrl);
    // 直链 resolve 不碰站客户端，原样回 plan。
    final plan = await repo.resolve(detail.drama, detail.episodes.first);
    expect(plan.url, work.playUrl);
  });

  test('黄色仓库纯数字番号回库里直链', () async {
    const hsckWork = WhosLocalWork(
      id: '010113-504',
      title: '独享三位美女姐妹 大城楓 遥惠美 美月',
      code: '010113-504',
      playUrl: 'https://example.com/hsck/010113-504/index.m3u8',
      playFroms: ['hsck', 'whos.tv', 'magnet'],
    );
    final drama = whosLocalToDrama(hsckWork, source: nvkuSourceId);
    expect(drama.sourceLabel, contains('黄色仓库'));
    expect(actressCodeOfDrama(drama), '010113-504');
    expect(isActressWorkDrama(drama), isTrue);
    final repo = XiuxianAppRepository(
      localLibrary: WhosLocalLibrary.fromWorks([hsckWork]),
    );
    final detail = await repo.detail(drama);
    expect(detail.episodes, hasLength(1));
    expect(detail.episodes.first.id, hsckWork.playUrl);
  });

  test('本地条目库里查不到诚实抛错没地址回空集', () async {
    final repo = XiuxianAppRepository(
      localLibrary: WhosLocalLibrary.fromWorks([
        const WhosLocalWork(id: '090521-100', title: '无地址', code: '090521-100'),
      ]),
    );
    final noUrl = whosLocalToDrama(
      const WhosLocalWork(id: '090521-100', title: '无地址', code: '090521-100'),
      source: nvkuSourceId,
    );
    expect((await repo.detail(noUrl)).episodes, isEmpty);
    final missing = whosLocalToDrama(work, source: nvkuSourceId);
    var threw = false;
    try {
      await repo.detail(missing);
    } catch (_) {
      threw = true;
    }
    expect(threw, isTrue);
  });
}
