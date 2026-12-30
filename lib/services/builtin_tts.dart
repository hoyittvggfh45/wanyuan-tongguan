import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ds_server_plugin.dart';
import 'edge_tts_token.dart';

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

/// 小说朗读风格。标准沿用原晓晓女声；真人/说书是新增的两种男声演绎，
/// 选了就走自带在线音色（系统引擎换不了音色性格），需要联网。
enum NovelNarrationStyle {
  standard(
    id: 'standard',
    label: '标准朗读',
    description: '晓晓女声，照原样朗读',
    voice: 'zh-CN-XiaoxiaoNeural',
    pitchPercent: 0,
    rateFactor: 1,
    volumePercent: 0,
  ),
  lifelike(
    id: 'lifelike',
    label: '真人朗读',
    description: '云希男声，自然口语感，像真人念书',
    voice: 'zh-CN-YunxiNeural',
    pitchPercent: -2,
    rateFactor: 0.98,
    volumePercent: 0,
  ),
  storytelling(
    id: 'storytelling',
    label: '说书朗读',
    description: '云扬男声，降调放慢、句间停顿，说书腔',
    voice: 'zh-CN-YunyangNeural',
    pitchPercent: -10,
    rateFactor: 0.9,
    volumePercent: 5,
  );

  const NovelNarrationStyle({
    required this.id,
    required this.label,
    required this.description,
    required this.voice,
    required this.pitchPercent,
    required this.rateFactor,
    required this.volumePercent,
  });

  final String id;
  final String label;
  final String description;
  final String voice;
  final int pitchPercent;
  final double rateFactor;
  final int volumePercent;

  /// 真人/说书靠在线音色演绎，系统引擎给不了，选了恒走自带引擎。
  bool get usesBuiltinVoice => this != NovelNarrationStyle.standard;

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
class EdgeTtsSynthesizer {
  /// 语速倍率（0.5–3），合成时换算成 SSML rate 百分比。
  double rate = 1;

  /// 当前朗读风格，initialize 时按用户偏好写入。
  NovelNarrationStyle style = NovelNarrationStyle.standard;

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
      if (template.isNotEmpty) {
        final url = template
            .replaceAll('{{speakText}}', Uri.encodeQueryComponent(text))
            .replaceAll('{{speakSpeedPct}}', '${((rate - 1) * 100).round()}');
        final response = await http
            .get(Uri.parse(url))
            .timeout(const Duration(seconds: 20));
        if (response.statusCode == 200 && response.bodyBytes.isNotEmpty) {
          return response.bodyBytes;
        }
      }
    } catch (_) {
      // 本机服务没起/超时：回落内置 Edge 在线合成。
    }
    Object? edgeError;
    if (_edgeBrokenUntil == null || DateTime.now().isAfter(_edgeBrokenUntil!)) {
      try {
        return await _edgeOnce(text);
      } catch (e) {
        edgeError = e;
        // 握手 403 是整路被拒（区域节点/token 世代），不是抖动：
        // 记住 10 分钟内不再每段空等握手，直接走备用路线。
        if ('$e'.contains('403')) {
          _edgeBrokenUntil = DateTime.now().add(const Duration(minutes: 10));
        } else {
          try {
            return await _edgeOnce(text);
          } catch (e2) {
            edgeError = e2;
          }
        }
      }
    }
    // 备用在线路线：百度翻译朗读（真网实测 140/500 字均回 mp3）。
    // Edge 在部分网络出口握手恒 403 时靠这条出声，音色是百度女声，
    // 不冒充所选 Edge 音色；两路都失败把两路原因一起明说。
    try {
      return await _baiduOnce(text);
    } catch (baiduError) {
      throw StateError(
        '在线朗读合成失败：Edge 路线 ${edgeError ?? '近期握手被拒已跳过'}；'
        '百度备用路线 $baiduError',
      );
    }
  }

  static DateTime? _edgeBrokenUntil;

  Future<Uint8List> _baiduOnce(String text) async {
    final spd = (5 * rate * style.rateFactor).round().clamp(3, 7);
    final uri = Uri.parse(
      'https://fanyi.baidu.com/gettts?lan=zh&spd=$spd&source=web'
      '&text=${Uri.encodeQueryComponent(text)}',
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
    // v2 token：2026-10 起服务端拒收 v1 握手（403），旧串整路断掉
    // 表现为听书加载超时；ConnectionId 与 muid cookie 照现行客户端带齐。
    String hex(int n) => List.generate(
      n,
      (_) => '0123456789ABCDEF'[Random.secure().nextInt(16)],
    ).join();
    final uri = Uri.parse(
      'wss://speech.platform.bing.com/consumer/speech/synthesize/readaloud/edge/v1'
      '?TrustedClientToken=$edgeTrustedClientToken'
      '&ConnectionId=${hex(32).toLowerCase()}'
      '&Sec-MS-GEC=${edgeSecMsGecV2(DateTime.now().toUtc())}'
      '&Sec-MS-GEC-Version=$edgeSecMsGecVersion',
    );
    final socket = await WebSocket.connect(
      uri.toString(),
      headers: {
        'User-Agent':
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
            '(KHTML, like Gecko) Chrome/143.0.0.0 Safari/537.36 Edg/143.0.0.0',
        'Origin': 'chrome-extension://jdiccldimpdaibmpdkjnbmckianbfold',
        'Pragma': 'no-cache',
        'Cache-Control': 'no-cache',
        'Accept-Encoding': 'gzip, deflate, br, zstd',
        'Accept-Language': 'en-US,en;q=0.9',
        'Cookie': 'muid=${hex(32)};',
      },
    ).timeout(const Duration(seconds: 8));
    final audio = BytesBuilder(copy: false);
    final done = Completer<void>();
    final sub = socket.listen(
      (data) {
        if (data is List<int>) {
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
      socket.add(edgeConfigMessage(DateTime.now().toUtc()));
      socket.add(
        edgeSsmlMessage(
          text,
          rate: rate,
          style: style,
          now: DateTime.now().toUtc(),
        ),
      );
      await done.future.timeout(const Duration(seconds: 18));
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
  required DateTime now,
}) {
  final random = Random.secure();
  final requestId = List.generate(
    32,
    (_) => '0123456789abcdef'[random.nextInt(16)],
  ).join();
  final percent = ((rate * style.rateFactor - 1) * 100).round().clamp(-50, 100);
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
      "<prosody pitch='${signed(style.pitchPercent)}' rate='$rateText' "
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
