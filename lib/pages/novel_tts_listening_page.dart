import 'dart:io';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/audio_extra.dart';
import '../models/audio_time_track.dart';
import '../models/chapter_media.dart';
import '../services/builtin_tts.dart';
import '../services/native_player.dart';
import '../services/novel_tts_audio.dart';
import '../services/novel_tts_preferences.dart';
import '../services/offline_tts.dart';
import '../services/offline_voice_pack.dart';
import '../services/scene_ambience.dart';
import '../widgets/audio/voice_settings_sheet.dart';
import '../services/system_tts.dart';
import 'audio_page.dart';

/// 其他书源小说听书 → 原生听书界面（[AudioPage]）。
///
/// 封面、章名、正文句、倍速、书架、下载、进度、目录、上下章、
/// 定时、智能朗读音色、边听边读全是原生那套；音频由
/// [NovelTtsAudio] 整章合成后喂播放器。「系统朗读」简陋页不再
/// 是其他书源的默认入口，只保留给设置里手动选了系统引擎的人。
AudioPage buildNovelTtsAudioPage({
  required SystemTtsBook book,
  double? startFraction,
  NovelNarrationStyle initialStyle = NovelNarrationStyle.storytelling,
  NovelTtsSynthesize? synthesizer,
  NativePlayer Function()? playerFactory,
  Future<Directory> Function()? directoryProvider,
}) {
  final audio = NovelTtsAudio(
    book,
    synthesizer: synthesizer,
    directoryProvider: directoryProvider,
  );
  return AudioPage(
    bookId: book.bookId,
    title: book.title,
    cover: book.coverUrl,
    chapters: book.chapters,
    startIndex: book.startIndex,
    startFraction: startFraction,
    initialToneId: initialStyle.id,
    resumeSession: false,
    // 渐进合成只等首段小切出声，60 秒足够三路音色各重试一轮；
    // 整章不再现场等合成完（补丁97整章等合成报加载超时定根）。
    sourceLoadTimeout: const Duration(seconds: 60),
    playerFactory: playerFactory,
    sourceLoader: (itemId, {toneId}) => audio.sourceFor(itemId, toneId: toneId),
    voicesLoader: () async => [
      for (final style in NovelNarrationStyle.values)
        AudioVoice(id: style.id, label: style.label),
      const AudioVoice(id: offlineTtsToneId, label: '离线朗读'),
    ],
    extrasLoader: (_) async => AudioExtras(
      tones: AudioToneSet(
        ttsTones: [
          for (final style in NovelNarrationStyle.values)
            AudioTone(
              id: style.id,
              title: style.label,
              description: style.description,
              badge: style == NovelNarrationStyle.lifelike ? '真人' : '',
              gender: style.gender,
            ),
          // 离线音色入口：引擎随下一整包带 sherpa-onnx 原生库，
          // 模型首次下载约14MB到应用存储；引擎没到之前点选明说
          // 缺什么，不假装离线能播（见 offline_tts.dart）。
          const AudioTone(
            id: offlineTtsToneId,
            title: '离线朗读',
            description: '下载离线声音包后断网合成男女多声',
            badge: '离线',
            gender: 1,
          ),
        ],
        // 边听边读打开的就是这本书本身：原著 id 与听书 id 同一个，
        // 目录/正文都由下面注入的 loader 给，不碰番茄接口。
        relatedNovel: RelatedWork(
          kind: 'book',
          id: book.bookId,
          title: book.title,
          cover: book.coverUrl,
          label: '原著小说',
        ),
      ),
    ),
    voiceCustomizationLoader: () async {
      final prefs = await NovelTtsPreferences.load();
      final voicePack = OfflineVoicePack();
      final voicePackReady = await voicePack.ready();
      final scenePackReady = await SceneAmbienceMixer.packReady();
      final voicePartial = voicePackReady
          ? 1.0
          : await voicePack.partialProgress();
      return VoiceCustomization(
        multiVoice: prefs.multiVoice,
        maleId: prefs.maleStyle.id,
        femaleId: prefs.femaleStyle.id,
        rateFactor: prefs.rateFactor,
        pitchPercent: prefs.pitchPercent,
        onChanged:
            ({
              bool? multiVoice,
              String? maleId,
              String? femaleId,
              double? rateFactor,
              int? pitchPercent,
            }) async {
              final current = await NovelTtsPreferences.load();
              await current
                  .copyWith(
                    multiVoice: multiVoice,
                    maleStyle: maleId == null
                        ? null
                        : NovelNarrationStyle.fromId(maleId),
                    femaleStyle: femaleId == null
                        ? null
                        : NovelNarrationStyle.fromId(femaleId),
                    rateFactor: rateFactor,
                    pitchPercent: pitchPercent,
                  )
                  .save();
            },
        onPreview: (voiceId) async {
          final current = await NovelTtsPreferences.load();
          await previewNovelVoice(
            NovelNarrationStyle.fromId(voiceId),
            userPitchPercent: current.pitchPercent,
            userRateFactor: current.rateFactor,
          );
        },
        sceneEnabled: prefs.sceneEnabled,
        sceneIntensity: prefs.sceneIntensity,
        sceneManualId: prefs.sceneManualId,
        onSceneChanged:
            ({
              bool? enabled,
              double? intensity,
              String? manualId,
              bool clearManual = false,
            }) async {
              final current = await NovelTtsPreferences.load();
              await current
                  .copyWith(
                    sceneEnabled: enabled,
                    sceneIntensity: intensity,
                    sceneManualId: manualId,
                    clearSceneManual: clearManual,
                  )
                  .save();
              await SceneAmbienceMixer.instance.refresh();
            },
        offlinePacks: [
          OfflinePackOption(
            id: 'voice',
            title: '男女多声语音包',
            description: 'Kokoro 多说话人 103 声（中文女 55/男 45），下载后断网朗读',
            sizeLabel: '约 200MB',
            downloaded: voicePackReady,
            resumeLabel: voicePartial > 0.005 && voicePartial < 1
                ? '已下 ${(voicePartial * 100).round()}%'
                : '',
          ),
          OfflinePackOption(
            id: 'scene',
            title: '场景音效包',
            description: '战场枪炮/雨夜/风雪/山林/城市/海边/室内 7 类',
            sizeLabel: '约 9MB',
            downloaded: scenePackReady,
          ),
        ],
        onDownloadPack: (packId, onProgress) async {
          if (packId == 'voice') {
            await OfflineVoicePack().download(onProgress: onProgress);
          } else {
            await SceneAmbienceMixer.ensurePack(onProgress: onProgress);
          }
        },
        sceneCurrentLabel: SceneAmbienceMixer.instance.currentLabel,
        routeLabel: novelTtsRouteLabel,
        voicePackProgress: OfflineVoicePack.progressNotifier,
        onDeletePack: (packId) async {
          if (packId == 'voice') {
            await OfflineVoicePack().delete();
          } else {
            await SceneAmbienceMixer.deletePack();
          }
        },
      );
    },
    subtitleLoader: audio.subtitleFor,
    timePointLoader: (itemId, toneId) async {
      final index = audio.indexOf(itemId);
      if (index < 0) return AudioTimeTrack.empty;
      return AudioTimeTrack(
        const [],
        textItemId: itemId,
        novelItemId: itemId,
        novelChapterTitle: book.chapters[index].title,
      );
    },
    contentLoader: audio.contentFor,
    excerptLoader: audio.excerptFor,
    directoryLoader: (_) async => book.chapters,
  );
}

/// 打开其他书源的原生听书页。音色沿用用户在朗读设置里选的风格。
Future<void> openNovelTtsListening(
  BuildContext context,
  SystemTtsBook book, {
  double? startFraction,
}) async {
  final prefs = await SystemTtsPreferences.load();
  // 没选过音色默认云扬说书（现场说书感），选过照用户选择。
  final sp = await SharedPreferences.getInstance();
  // 旧默认 standard（晓晓女声）是历史默认值不是用户选择，
  // 与没选过同口径默认云扬说书男声；选过其他音色照选择
  // （旁白选择已在 sourceFor 落盘）。
  final savedStyle = sp.getString('system_tts_style');
  final initialStyle =
      savedStyle == null || savedStyle == NovelNarrationStyle.standard.id
      ? NovelNarrationStyle.storytelling
      : prefs.style;
  if (!context.mounted) return;
  await Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => buildNovelTtsAudioPage(
        book: book,
        startFraction: startFraction,
        initialStyle: initialStyle,
      ),
    ),
  );
}

/// 用户是否在设置里手动选了系统 TTS 引擎（非自带在线朗读）。
/// 选了才保留旧「系统朗读」页；没选过/选自带的一律进原生听书页，
/// 不让旧的听书方式偏好把人困在简陋页里。
Future<bool> manualSystemTtsEngineSelected() async {
  final prefs = await SystemTtsPreferences.load();
  final engine = prefs.engine;
  return engine != null && engine != builtinTtsEnginePackage;
}
