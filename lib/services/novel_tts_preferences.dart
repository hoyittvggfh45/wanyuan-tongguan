import 'package:shared_preferences/shared_preferences.dart';

import 'builtin_tts.dart';

/// 小说听书音色偏好：多人朗读开关、男声/女声音色、语速、音调。
/// 旁白音色就是听书页当前选中的音色（toneId），不在这里重复存。
class NovelTtsPreferences {
  const NovelTtsPreferences({
    this.multiVoice = true,
    this.maleStyle = NovelNarrationStyle.lifelike,
    this.femaleStyle = NovelNarrationStyle.standard,
    this.rateFactor = 1,
    this.pitchPercent = 0,
    this.sceneEnabled = true,
    this.sceneIntensity = 0.35,
    this.sceneManualId,
  });

  /// 多人朗读：旁白/男声/女声分角色。默认开（用户令「至少多人
  /// 语音真人那种」），关掉回单音色整章。
  final bool multiVoice;
  final NovelNarrationStyle maleStyle;
  final NovelNarrationStyle femaleStyle;

  /// 合成语速倍率 0.7..1.4，叠加播放倍速。
  final double rateFactor;

  /// 合成音调偏移 -30..30（百分比）。
  final int pitchPercent;

  /// 场景音效开关（战场枪炮/雨夜等混在旁白下）。默认开，
  /// 强度低不盖人声；用户关了记持久化。
  final bool sceneEnabled;

  /// 场景声强度 0..1。
  final double sceneIntensity;

  /// 手动选定场景 id；null 表示按正文自动判定。
  final String? sceneManualId;

  /// 缓存键签名：任一音色参数变了，整章缓存不能复用旧合成。
  String get cacheSignature =>
      '${multiVoice ? 'multi' : 'single'}|${maleStyle.id}|'
      '${femaleStyle.id}|${rateFactor.toStringAsFixed(2)}|$pitchPercent';

  NovelTtsPreferences copyWith({
    bool? multiVoice,
    NovelNarrationStyle? maleStyle,
    NovelNarrationStyle? femaleStyle,
    double? rateFactor,
    int? pitchPercent,
    bool? sceneEnabled,
    double? sceneIntensity,
    String? sceneManualId,
    bool clearSceneManual = false,
  }) => NovelTtsPreferences(
    multiVoice: multiVoice ?? this.multiVoice,
    maleStyle: maleStyle ?? this.maleStyle,
    femaleStyle: femaleStyle ?? this.femaleStyle,
    rateFactor: (rateFactor ?? this.rateFactor).clamp(0.7, 1.4),
    pitchPercent: (pitchPercent ?? this.pitchPercent).clamp(-30, 30),
    sceneEnabled: sceneEnabled ?? this.sceneEnabled,
    sceneIntensity: (sceneIntensity ?? this.sceneIntensity).clamp(0.0, 1.0),
    sceneManualId: clearSceneManual
        ? null
        : (sceneManualId ?? this.sceneManualId),
  );

  static NovelTtsPreferences _current = const NovelTtsPreferences();

  /// 最近一次 load/save 的值，合成器同步读语速音调不用等读盘。
  static NovelTtsPreferences get current => _current;

  static Future<NovelTtsPreferences> load() async {
    try {
      final sp = await SharedPreferences.getInstance();
      final rate = sp.getDouble('novel_tts_rate_factor') ?? 1;
      _current = NovelTtsPreferences(
        multiVoice: sp.getBool('novel_tts_multi_voice') ?? true,
        maleStyle: sp.getString('novel_tts_male_voice') == null
            ? NovelNarrationStyle.lifelike
            : NovelNarrationStyle.fromId(sp.getString('novel_tts_male_voice')),
        femaleStyle: sp.getString('novel_tts_female_voice') == null
            ? NovelNarrationStyle.standard
            : NovelNarrationStyle.fromId(
                sp.getString('novel_tts_female_voice'),
              ),
        rateFactor: rate.isFinite ? rate.clamp(0.7, 1.4) : 1,
        pitchPercent: (sp.getInt('novel_tts_pitch') ?? 0).clamp(-30, 30),
        sceneEnabled: sp.getBool('novel_tts_scene_enabled') ?? true,
        sceneIntensity: (sp.getDouble('novel_tts_scene_intensity') ?? 0.35)
            .clamp(0.0, 1.0),
        sceneManualId: sp.getString('novel_tts_scene_manual'),
      );
    } catch (_) {
      _current = const NovelTtsPreferences();
    }
    return _current;
  }

  Future<void> save() async {
    _current = this;
    final sp = await SharedPreferences.getInstance();
    await sp.setBool('novel_tts_multi_voice', multiVoice);
    await sp.setString('novel_tts_male_voice', maleStyle.id);
    await sp.setString('novel_tts_female_voice', femaleStyle.id);
    await sp.setDouble('novel_tts_rate_factor', rateFactor);
    await sp.setInt('novel_tts_pitch', pitchPercent);
    await sp.setBool('novel_tts_scene_enabled', sceneEnabled);
    await sp.setDouble('novel_tts_scene_intensity', sceneIntensity);
    if (sceneManualId == null) {
      await sp.remove('novel_tts_scene_manual');
    } else {
      await sp.setString('novel_tts_scene_manual', sceneManualId!);
    }
  }
}
