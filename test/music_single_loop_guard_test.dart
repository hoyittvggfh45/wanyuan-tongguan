import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('单曲循环守卫在宿主：原生 loop+歌尾兜底重解析', () {
    // 用户 2026-12-23 20:57「单曲循环唱完就停止了没有
    // 循环」：MusicK 页面 JS 只在 ended 时回跳 play()
    // 且失败吞掉不重试，链失效就停在歌尾。宿主注入
    // 守卫给 audio 设原生 loop，睡眠定时播完当前首
    // 不设，歌尾停住兜底回跳/重解析。
    final host = File(
      'android/hotpatch-dex/src/com/hongmeng/hotpatch/'
      'VpmModuleHost.java',
    ).readAsStringSync();
    expect(host, contains('__hmSingleLoopGuard'));
    expect(host, contains("P.mode==='one'"));
    expect(host, contains('a.loop=wantLoop'));
    // 睡眠定时「播完当前首」照常停，不被 loop 顶掉。
    expect(host, contains("MU.sleepState().mode==='after'"));
    // 用户已暂停（wantPlay=false）不强行重播。
    expect(host, contains('!P.wantPlay'));
    // 歌尾兜底：回跳重播，起不来走模块重解析。
    expect(host, contains('a.currentTime=0'));
    expect(host, contains('MU.playerToggle'));
    // 注入与生命周期：周期重注入（页面重载标记消失），
    // dispose 停守卫，收起保活不 dispose 照跑。
    expect(host, contains('evaluateJavascript'));
    expect(host, contains('startSingleLoopGuard();'));
    expect(host, contains('stopSingleLoopGuard();'));
  });
}
