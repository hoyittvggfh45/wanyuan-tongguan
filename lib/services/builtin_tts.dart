import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ds_server_plugin.dart';
import 'edge_tts_token.dart';
import 'edge_ws.dart';
import 'offline_voice_pack.dart';

import 'native_player.dart';

/// 壳自带朗读引擎：不依赖手机已装的系统 TTS。
///
/// 鸿蒙 NEXT 走卓易通容器时，容器外装的 TTS 引擎（MultiTTS 等）在容器里
/// 查不到，`TextToSpeech` 引擎列表为空，任何书源的小说点听书都报「未找到
/// 朗读引擎」。这里用 Edge 在线中文音色合成逐句音频、走壳自己的播放器出
/// 声，事件口径与原生 `SystemTtsPlugin` 一致（start/done/error + id），
/// 上层朗读会话不用分叉。需要联网；有系统引擎时仍优先系统引擎（离线、
/// 音色由用户选），本引擎只在系统引擎缺失/启动失败/用户选了自带时接管。
const builtinTtsEnginePackage = 'builtin.online.tts';
const builtinTtsEngineLabel = '自带在线朗读（无需系统引擎）';

typedef BuiltinTtsSynthesizer = Future<Uint8List> Function(String text);

/// 小说朗读音色目录。2026-12-30 用户报「tts没有其他声音太死板」
/// 「至少多人语音真人那种」：由原三档扩成 Edge 中文音色全量。
/// 清单照 Edge 朗读音色表真网核过（voices/list 200，中文 GA 共
/// 14 个）；晓辰/晓涵/云枫等 Azure 目录音色不在 Edge 朗读表里、
/// 合成必死，不列。默认云希真人男声，不再默认死板标准档。
enum NovelNarrationStyle {
  lifelike(
    id: 'lifelike',
    label: '云希·真人',
    description: '男声·阳光自然，像真人念书（默认）',
    voice: 'zh-CN-YunxiNeural',
    gender: 1,
    pitchPercent: -2,
    rateFactor: 0.98,
    volumePercent: 0,
  ),
  standard(
    id: 'standard',
    label: '晓晓·温暖',
    description: '女声·温暖自然，适合小说旁白',
    voice: 'zh-CN-XiaoxiaoNeural',
    gender: 2,
    pitchPercent: 0,
    rateFactor: 1,
    volumePercent: 0,
  ),
  xiaoyi(
    id: 'xiaoyi',
    label: '晓伊·活泼',
    description: '女声·活泼灵动',
    voice: 'zh-CN-XiaoyiNeural',
    gender: 2,
    pitchPercent: 2,
    rateFactor: 1,
    volumePercent: 0,
  ),
  yunjian(
    id: 'yunjian',
    label: '云健·激情',
    description: '男声·有力量，适合热血段落',
    voice: 'zh-CN-YunjianNeural',
    gender: 1,
    pitchPercent: 0,
    rateFactor: 1,
    volumePercent: 0,
  ),
  yunxia(
    id: 'yunxia',
    label: '云夏·少年',
    description: '男声·少年感，清亮',
    voice: 'zh-CN-YunxiaNeural',
    gender: 1,
    pitchPercent: 4,
    rateFactor: 1,
    volumePercent: 0,
  ),
  storytelling(
    id: 'storytelling',
    label: '云扬·说书',
    description: '男声·降调放慢、句间停顿，说书腔',
    voice: 'zh-CN-YunyangNeural',
    gender: 1,
    pitchPercent: -10,
    rateFactor: 0.9,
    volumePercent: 5,
  ),
  xiaobei(
    id: 'xiaobei',
    label: '晓北·辽宁',
    description: '女声·东北口音，幽默',
    voice: 'zh-CN-liaoning-XiaobeiNeural',
    gender: 2,
    pitchPercent: 0,
    rateFactor: 1,
    volumePercent: 0,
  ),
  xiaoni(
    id: 'xiaoni',
    label: '晓妮·陕西',
    description: '女声·陕西口音，明亮',
    voice: 'zh-CN-shaanxi-XiaoniNeural',
    gender: 2,
    pitchPercent: 0,
    rateFactor: 1,
    volumePercent: 0,
  ),
  xiaochenTw(
    id: 'xiaochen_tw',
    label: '晓臻·台湾',
    description: '女声·台湾腔，亲切',
    voice: 'zh-TW-HsiaoChenNeural',
    gender: 2,
    pitchPercent: 0,
    rateFactor: 1,
    volumePercent: 0,
  ),
  xiaoyuTw(
    id: 'xiaoyu_tw',
    label: '晓雨·台湾',
    description: '女声·台湾腔，柔和',
    voice: 'zh-TW-HsiaoYuNeural',
    gender: 2,
    pitchPercent: 0,
    rateFactor: 1,
    volumePercent: 0,
  ),
  yunjheTw(
    id: 'yunjhe_tw',
    label: '云哲·台湾',
    description: '男声·台湾腔，温和',
    voice: 'zh-TW-YunJheNeural',
    gender: 1,
    pitchPercent: 0,
    rateFactor: 1,
    volumePercent: 0,
  ),
  hiugaaiHk(
    id: 'hiugaai_hk',
    label: '晓佳·粤语',
    description: '女声·粤语',
    voice: 'zh-HK-HiuGaaiNeural',
    gender: 2,
    pitchPercent: 0,
    rateFactor: 1,
    volumePercent: 0,
  ),
  hiumaanHk(
    id: 'hiumaan_hk',
    label: '晓曼·粤语',
    description: '女声·粤语',
    voice: 'zh-HK-HiuMaanNeural',
    gender: 2,
    pitchPercent: 0,
    rateFactor: 1,
    volumePercent: 0,
  ),
  wanlungHk(
    id: 'wanlung_hk',
    label: '云龙·粤语',
    description: '男声·粤语',
    voice: 'zh-HK-WanLungNeural',
    gender: 1,
    pitchPercent: 0,
    rateFactor: 1,
    volumePercent: 0,
  );

  const NovelNarrationStyle({
    required this.id,
    required this.label,
    required this.description,
    required this.voice,
    required this.gender,
    required this.pitchPercent,
    required this.rateFactor,
    required this.volumePercent,
  });

  final String id;
  final String label;
  final String description;
  final String voice;

  /// 1 男声、2 女声（与 AudioTone.gender 口径一致）。
  final int gender;
  final int pitchPercent;
  final double rateFactor;
  final int volumePercent;

  bool get isMale => gender == 1;

  /// 非标准档靠在线音色演绎，系统引擎换不了，选了恒走自带引擎。
  bool get usesBuiltinVoice => this != NovelNarrationStyle.standard;

  /// 首选音色合成失败时的回退顺序：只在同性别内换（2026-12-30
  /// 用户报换男声还是女声——跨性别回退正是元凶之一），同性别
  /// 自然音色优先，最多三路，不把 14 个音色逐个空等一遍。
  List<NovelNarrationStyle> get fallbackOrder {
    final order = <NovelNarrationStyle>[this];
    void add(NovelNarrationStyle style) {
      if (!order.contains(style) && style.isMale == isMale) {
        order.add(style);
      }
    }

    if (isMale) {
      add(NovelNarrationStyle.lifelike);
      add(NovelNarrationStyle.yunjian);
      add(NovelNarrationStyle.storytelling);
    } else {
      add(NovelNarrationStyle.standard);
      add(NovelNarrationStyle.xiaoyi);
    }
    return order.take(3).toList();
  }

  static NovelNarrationStyle fromId(String? id) => values.firstWhere(
    (style) => style.id == id,
    orElse: () => NovelNarrationStyle.standard,
  );
}

/// 一句合成音频的播放器。播完 [play] 才完成；[stop] 让在途 [play] 提前结束。
abstract class BuiltinTtsPlayer {
  Future<void> play(Uint8List mp3);
  Future<void> stop();
}

class _NativeBuiltinTtsPlayer implements BuiltinTtsPlayer {
  NativePlayer? _player;
  Completer<void>? _done;
  bool _stopped = false;

  @override
  Future<void> play(Uint8List mp3) async {
    final dir = await getTemporaryDirectory();
    final file = File(
      '${dir.path}/builtin_tts_${DateTime.now().microsecondsSinceEpoch}.mp3',
    );
    await file.writeAsBytes(mp3, flush: true);
    if (_stopped) return;
    // systemTts 标记豁免播放门禁：门禁会暂停朗读会话本身，逐句播放器
    // 一出声就把自己停掉，其他书源的自带朗读永远没声音。
    final player = _player = NativePlayer(
      audioOnly: true,
      systemTts: true,
      listening: true,
    );
    final done = _done = Completer<void>();
    final subs = <StreamSubscription<dynamic>>[
      player.completedStream.listen((completed) {
        if (completed && !done.isCompleted) done.complete();
      }),
      player.errorStream.listen((error) {
        if (!done.isCompleted) done.completeError(error);
      }),
    ];
    try {
      await player.create('file://${file.path}', '');
      if (_stopped) return;
      await player.play();
      await done.future;
    } finally {
      for (final sub in subs) {
        unawaited(sub.cancel());
      }
      await player.dispose();
      if (identical(_player, player)) _player = null;
      try {
        await file.delete();
      } catch (_) {}
    }
  }

  @override
  Future<void> stop() async {
    _stopped = true;
    final done = _done;
    if (done != null && !done.isCompleted) done.complete();
    try {
      await _player?.pause();
    } catch (_) {}
  }
}

class _Utterance {
  _Utterance(this.text, this.id, this.audio);
  final String text;
  final String id;

  /// 入队即开始合成：上层会提前排下一句，合成与当前句播放重叠，不留空档。
  final Future<Uint8List> audio;
}

class BuiltinTtsEngine {
  BuiltinTtsEngine({
    BuiltinTtsSynthesizer? synthesizer,
    BuiltinTtsPlayer Function()? playerFactory,
  }) : _synthesizer = synthesizer ?? EdgeTtsSynthesizer().call,
       _playerFactory = playerFactory ?? _NativeBuiltinTtsPlayer.new;

  final BuiltinTtsSynthesizer _synthesizer;
  final BuiltinTtsPlayer Function() _playerFactory;
  final _events = StreamController<Map<String, Object?>>.broadcast();
  final List<_Utterance> _queue = [];
  BuiltinTtsPlayer? _player;
  bool _pumping = false;
  int _generation = 0;

  Stream<Map<String, Object?>> get events => _events.stream;
  bool active = false;

  /// 返回单句最大字数，与原生 initialize 的回包口径一致。
  int initialize() {
    active = true;
    return 300;
  }

  Future<void> speak(String text, String id, {bool queue = false}) async {
    if (!queue) await _flush();
    final generation = _generation;
    // 不在同一音色上重试：失败由上层回退链换音色/引擎，同一路网络
    // 再等一遍只是把静默时间翻倍（用户截图本章0%不能读）。
    final audio = _synthesizer(text);
    // 队列被冲掉时这句可能永远没人 await，提前挂空处理防未捕获异步错误；
    // 真正消费时仍能拿到同一个 future 的结果/错误。
    audio.ignore();
    _queue.add(_Utterance(text, id, audio));
    unawaited(_pump(generation));
  }

  Future<void> _pump(int generation) async {
    if (_pumping) return;
    _pumping = true;
    try {
      while (generation == _generation && _queue.isNotEmpty) {
        final utterance = _queue.removeAt(0);
        try {
          final mp3 = await utterance.audio;
          if (generation != _generation) return;
          if (mp3.isEmpty) throw StateError('自带朗读合成失败，请检查网络后重试');
          _events.add({'type': 'start', 'id': utterance.id});
          final player = _player = _playerFactory();
          // 播放器卡死不报完成也不能无限静默：一句最长300字，
          // 90秒还没播完判失败，上层换引擎续念。
          await player.play(mp3).timeout(const Duration(seconds: 90));
          if (generation != _generation) return;
          _events.add({'type': 'done', 'id': utterance.id});
        } catch (e) {
          if (generation != _generation) return;
          _queue.clear();
          _events.add({'type': 'error', 'id': utterance.id});
          return;
        } finally {
          _player = null;
        }
      }
    } finally {
      _pumping = false;
      // flush 后新一代入队时旧 pump 还没退出，新 pump 被 _pumping 挡下：
      // 这里补跑一代，避免新句卡在队列里没人播。
      if (_queue.isNotEmpty) unawaited(_pump(_generation));
    }
  }

  Future<void> _flush() async {
    _generation++;
    _queue.clear();
    final player = _player;
    _player = null;
    try {
      await player?.stop();
    } catch (_) {}
  }

  /// 停当前句并清队列，不发事件（与原生 stop/pause 口径一致：上层靠自己
  /// 的代次作废旧句，续播时从当前偏移重新 speak）。
  Future<void> stop() => _flush();

  Future<void> shutdown() async {
    active = false;
    await _flush();
  }
}

/// Edge 在线合成：逐句一条 WebSocket，收 mp3。音色随朗读风格走
/// （标准晓晓 / 真人云希 / 说书云扬）。
/// 最近一次合成实际走的路线与音色（声音设置明示，不让用户猜
/// 为什么选了男声听到的还是女声）：在线 Edge·云希·真人 /
/// 离线 Kokoro·云希·真人 / 百度备用·晓晓·温暖。
final ValueNotifier<String> novelTtsRouteLabel = ValueNotifier('尚未合成');

class EdgeTtsSynthesizer {
  /// 语速倍率（0.5–3），合成时换算成 SSML rate 百分比。
  double rate = 1;

  /// 当前朗读风格，initialize 时按用户偏好写入。
  NovelNarrationStyle style = NovelNarrationStyle.lifelike;

  /// 用户在听书页调的音调偏移（百分比，-30..30），叠加音色自带音调。
  int userPitchPercent = 0;

  /// 用户在听书页调的语速倍率（0.7..1.4），叠加播放倍速与音色语速。
  double userRateFactor = 1;

  Future<Uint8List> call(String text) async {
    // ra-tts 服务消费端：市场装完写 prefs ra_tts_url 模板
    // （{{speakText}}/{{speakSpeedPct}} 占位），优先走本机
    // 网络朗读服务，失败回落内置 Edge，不假报。
    try {
      // 先拉起再读模板：自动换口后 prefs 已同步新口，
      // 先读旧模板这一句会打旧口回落内置。
      await DsServerPluginStore.instance.ensureRunning('ra-tts');
      final prefs = await SharedPreferences.getInstance();
      final template = (prefs.getString('ra_tts_url') ?? '').trim();
      // 模板没有音色占位时服务只会回它自己的默认音色（多为女声），
      // 选了男声还走它就是「换男声还是女声」。带 {{voice}} 占位
      // 才用并把所选音色传过去，否则跳过走离线/Edge 真音色路。
      if (template.isNotEmpty && template.contains('{{voice}}')) {
        final url = template
            .replaceAll('{{speakText}}', Uri.encodeQueryComponent(text))
            .replaceAll('{{voice}}', Uri.encodeQueryComponent(style.voice))
            .replaceAll('{{speakSpeedPct}}', '${((rate - 1) * 100).round()}');
        final response = await http
            .get(Uri.parse(url))
            .timeout(const Duration(seconds: 20));
        if (response.statusCode == 200 && response.bodyBytes.isNotEmpty) {
          novelTtsRouteLabel.value = '本机朗读服务·${style.label}';
          return response.bodyBytes;
        }
      }
    } catch (_) {
      // 本机服务没起/超时：回落内置 Edge 在线合成。
    }
    // 离线声音包已下载：本机合成真男女多声，断网可用且性别
    // 不丢，优先于在线路。没下载跳过，不挡在线。
    try {
      final pack = OfflineVoicePack();
      if (await pack.ready()) {
        final audio = await pack.synthesize(
          text,
          style,
          speed: (rate * style.rateFactor * userRateFactor).clamp(0.6, 1.8),
        );
        novelTtsRouteLabel.value = '离线 Kokoro·${style.label}';
        return audio;
      }
    } catch (_) {
      // 离线合成失败回落在线路，不把整章打死。
    }
    Object? edgeError;
    if (_edgeBrokenUntil == null || DateTime.now().isAfter(_edgeBrokenUntil!)) {
      try {
        final audio = await _edgeOnce(text);
        novelTtsRouteLabel.value = '在线 Edge·${style.label}';
        return audio;
      } catch (e) {
        edgeError = e;
        // 握手 403 是整路被拒（区域节点/token 世代），不是抖动：
        // 记住 10 分钟内不再每段空等握手，直接走备用路线。
        if ('$e'.contains('403')) {
          _edgeBrokenUntil = DateTime.now().add(const Duration(minutes: 10));
        } else {
          try {
            final audio = await _edgeOnce(text);
            novelTtsRouteLabel.value = '在线 Edge·${style.label}';
            return audio;
          } catch (e2) {
            edgeError = e2;
          }
        }
      }
    }
    // 备用在线路线：百度翻译朗读只有一个女声，只给女声音色用；
    // 男声绝不落百度女声冒充（用户报换男声还是女声定根），
    // 男声全路失败明说并指离线声音包。
    if (!style.isMale) {
      try {
        final audio = await _baiduOnce(text);
        novelTtsRouteLabel.value = '百度备用·${style.label}（单女声）';
        return audio;
      } catch (baiduError) {
        throw StateError(
          '在线朗读合成失败：Edge 路线 ${edgeError ?? '近期握手被拒已跳过'}；'
          '百度备用路线 $baiduError',
        );
      }
    }
    throw StateError(
      '男声音色在线合成失败（Edge 路线 ${edgeError ?? '近期握手被拒已跳过'}），'
      '不拿女声冒充；在声音设置下载离线声音包后断网也能男声朗读',
    );
  }

  static DateTime? _edgeBrokenUntil;

  Future<Uint8List> _baiduOnce(String text) async {
    final uri = baiduTtsUri(
      text,
      style: style,
      rate: rate,
      userRateFactor: userRateFactor,
    );
    final response = await http
        .get(
          uri,
          headers: const {
            'User-Agent':
                'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
                'AppleWebKit/537.36 Chrome/143.0.0.0 Safari/537.36',
            'Referer': 'https://fanyi.baidu.com/',
          },
        )
        .timeout(const Duration(seconds: 25));
    if (response.statusCode != 200 || response.bodyBytes.isEmpty) {
      throw StateError('HTTP ${response.statusCode} 回空音频');
    }
    return response.bodyBytes;
  }

  Future<Uint8List> _edgeOnce(String text) async {
    // v2 token + 手写 WebSocket 握手：Dart 内置 WS 头形态被
    // 服务端指纹拒收 403（手机同型），手写按现行客户端头序
    // 发出即 101（见 edge_ws.dart 定根）。
    String hex(int n) => List.generate(
      n,
      (_) => '0123456789ABCDEF'[Random.secure().nextInt(16)],
    ).join();
    final path =
        '/consumer/speech/synthesize/readaloud/edge/v1'
        '?TrustedClientToken=$edgeTrustedClientToken'
        '&ConnectionId=${hex(32).toLowerCase()}'
        '&Sec-MS-GEC=${edgeSecMsGecV2(DateTime.now().toUtc())}'
        '&Sec-MS-GEC-Version=$edgeSecMsGecVersion';
    final socket = await EdgeWebSocket.connect(
      path,
    ).timeout(const Duration(seconds: 12));
    final audio = BytesBuilder(copy: false);
    final done = Completer<void>();
    final sub = socket.messages.listen(
      (data) {
        if (data is Uint8List) {
          final chunk = edgeAudioChunk(data);
          if (chunk != null) audio.add(chunk);
        } else if (data is String && data.contains('Path:turn.end')) {
          if (!done.isCompleted) done.complete();
        }
      },
      onError: (Object e) {
        if (!done.isCompleted) done.completeError(e);
      },
      onDone: () {
        if (!done.isCompleted) done.complete();
      },
    );
    try {
      socket.sendText(edgeConfigMessage(DateTime.now().toUtc()));
      socket.sendText(
        edgeSsmlMessage(
          text,
          rate: rate,
          style: style,
          userPitchPercent: userPitchPercent,
          userRateFactor: userRateFactor,
          now: DateTime.now().toUtc(),
        ),
      );
      await done.future.timeout(const Duration(seconds: 25));
    } finally {
      unawaited(sub.cancel());
      try {
        await socket.close();
      } catch (_) {}
    }
    final bytes = audio.takeBytes();
    if (bytes.isEmpty) throw StateError('自带朗读合成失败，请检查网络后重试');
    return bytes;
  }
}

String _edgeTimestamp(DateTime utc) {
  const weekdays = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
  const months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];
  String two(int v) => v.toString().padLeft(2, '0');
  return '${weekdays[utc.weekday - 1]} ${months[utc.month - 1]} ${two(utc.day)} '
      '${utc.year} ${two(utc.hour)}:${two(utc.minute)}:${two(utc.second)} '
      'GMT+0000 (Coordinated Universal Time)';
}

String edgeConfigMessage(DateTime utcNow) =>
    'X-Timestamp:${_edgeTimestamp(utcNow)}\r\n'
    'Content-Type:application/json; charset=utf-8\r\n'
    'Path:speech.config\r\n\r\n'
    '{"context":{"synthesis":{"audio":{"metadataoptions":'
    '{"sentenceBoundaryEnabled":"false","wordBoundaryEnabled":"false"},'
    '"outputFormat":"audio-24khz-48kbitrate-mono-mp3"}}}}';

String edgeSsmlMessage(
  String text, {
  required double rate,
  NovelNarrationStyle style = NovelNarrationStyle.standard,
  int userPitchPercent = 0,
  double userRateFactor = 1,
  required DateTime now,
}) {
  final random = Random.secure();
  final requestId = List.generate(
    32,
    (_) => '0123456789abcdef'[random.nextInt(16)],
  ).join();
  final percent = ((rate * style.rateFactor * userRateFactor - 1) * 100)
      .round()
      .clamp(-50, 100);
  final rateText = percent >= 0 ? '+$percent%' : '$percent%';
  String signed(int v) => v >= 0 ? '+$v%' : '$v%';
  final escaped = text
      .replaceAll(RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F]'), '')
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&apos;');
  // 说书腔：句读后留气口。break 是标准 SSML，Edge 合成认；标准/真人
  // 不加，免得逐句合成里停顿叠停顿拖慢。
  final body = style == NovelNarrationStyle.storytelling
      ? escaped
            .replaceAllMapped(
              RegExp(r'([。！？；…])'),
              (m) => "${m[1]}<break time='280ms'/>",
            )
            .replaceAllMapped(
              RegExp(r'([，、：])'),
              (m) => "${m[1]}<break time='140ms'/>",
            )
      : escaped;
  return 'X-RequestId:$requestId\r\n'
      'Content-Type:application/ssml+xml\r\n'
      'X-Timestamp:${_edgeTimestamp(now)}Z\r\n'
      'Path:ssml\r\n\r\n'
      "<speak version='1.0' xmlns='http://www.w3.org/2001/10/synthesis' "
      "xml:lang='zh-CN'><voice name='${style.voice}'>"
      "<prosody pitch='${signed((style.pitchPercent + userPitchPercent).clamp(-50, 50))}' rate='$rateText' "
      "volume='${signed(style.volumePercent)}'>$body</prosody>"
      '</voice></speak>';
}

/// 二进制帧：前 2 字节大端头长，头里 `Path:audio` 的帧后半截才是 mp3。
Uint8List? edgeAudioChunk(List<int> frame) {
  if (frame.length < 2) return null;
  final headerLength = (frame[0] << 8) | frame[1];
  if (frame.length < 2 + headerLength) return null;
  final header = ascii.decode(
    frame.sublist(2, 2 + headerLength),
    allowInvalid: true,
  );
  if (!header.contains('Path:audio')) return null;
  return Uint8List.fromList(frame.sublist(2 + headerLength));
}

/// 百度备用路线的请求地址。百度翻译朗读只有一个女声音色、per/pit
/// 参数真网实测被服务端忽略（同文回同哈希），男女近似只能靠
/// per 传参（服务端哪天认了即生效）加语速差区分角色：男声慢一档，
/// 多人模式落百度时男女对话不至于全同声同速。
Uri baiduTtsUri(
  String text, {
  required NovelNarrationStyle style,
  double rate = 1,
  double userRateFactor = 1,
}) {
  final roleOffset = style.isMale ? -1 : 0;
  final spd = (5 * rate * style.rateFactor * userRateFactor + roleOffset)
      .round()
      .clamp(3, 7);
  final per = style.isMale ? 3 : 0;
  return Uri.parse(
    'https://fanyi.baidu.com/gettts?lan=zh&spd=$spd&per=$per&source=web'
    '&text=${Uri.encodeQueryComponent(text)}',
  );
}

/// 音色试听：合成一句示例并用壳自己的播放器播。调用方先暂停正文
/// 播放，免得试听与朗读双声。
Future<void> previewNovelVoice(
  NovelNarrationStyle style, {
  int userPitchPercent = 0,
  double userRateFactor = 1,
}) async {
  final synthesizer = EdgeTtsSynthesizer()
    ..style = style
    ..userPitchPercent = userPitchPercent
    ..userRateFactor = userRateFactor;
  final audio = await synthesizer('夜色渐深，他推开门，轻声说道：我们回家吧。');
  if (audio.isEmpty) throw StateError('试听合成失败，请检查网络后重试');
  await _NativeBuiltinTtsPlayer().play(audio);
}
