/// 女优资料信息行（2026-12-18 用户令：头像那里加上女优信息
/// 多少岁、什么时候出道、胸围多少这些）。
///
/// 数据口径：只认真实资料，有才显示、缺的隐藏、不编造。
/// 来源三路归一到 about 键值对：
/// - 库内 actresses 可选资料列（debut_year/measurements/height/
///   birth，missav5 合并带入后随库到手机）；
/// - whos 人物页简介 about（生日/身高/三围/出道年等键）；
/// - 补全链落本地覆盖层的 about（setPersonAbout）。
/// 年龄由生日按今天算；只有出道年就只显出道年，不反推年龄。
library;

/// 库行可选资料列 → about 归一键（列不存在/为空不产生条目）。
Map<String, String> actressProfileAboutFromRow(Map<String, Object?> row) {
  final about = <String, String>{};
  void put(String key, Object? value) {
    final text = value?.toString().trim() ?? '';
    if (text.isNotEmpty) about[key] = text;
  }

  put('出道', row['debut_year']);
  put('三围', row['measurements']);
  put('身高', row['height']);
  put('生日', row['birth']);
  return about;
}

String _pick(Map<String, String> about, List<String> keys) {
  for (final entry in about.entries) {
    final key = entry.key.trim().toLowerCase();
    if (keys.contains(key) && entry.value.trim().isNotEmpty) {
      return entry.value.trim();
    }
  }
  return '';
}

/// 生日文本 → 年龄（岁）；认不出/不合理回 null 不显示。
int? actressAgeFromBirth(String birth, {DateTime? now}) {
  final match = RegExp(r'(19|20)\d{2}').firstMatch(birth);
  if (match == null) return null;
  final year = int.parse(match.group(0)!);
  final today = now ?? DateTime.now();
  var age = today.year - year;
  final md = RegExp(
    r'(?:19|20)\d{2}\D{0,3}(\d{1,2})\D{1,3}(\d{1,2})',
  ).firstMatch(birth);
  if (md != null) {
    final month = int.parse(md.group(1)!);
    final day = int.parse(md.group(2)!);
    if (month >= 1 && month <= 12 && day >= 1 && day <= 31) {
      if (today.month < month ||
          (today.month == month && today.day < day)) {
        age--;
      }
    }
  }
  if (age < 18 || age > 90) return null;
  return age;
}

/// 头像旁信息行：年龄 · 出道年 · 身高 · 三围/罩杯。
/// 全缺回空串（整行不显示）。
String actressProfileInfoLine(
  Map<String, String> about, {
  DateTime? now,
}) {
  if (about.isEmpty) return '';
  final parts = <String>[];

  final birth = _pick(about, const [
    '生日', '出生', '出生日期', '生年月日', '誕生日', 'birth', 'birthday',
  ]);
  final age = birth.isEmpty ? null : actressAgeFromBirth(birth, now: now);
  if (age != null) {
    parts.add('$age岁');
  } else {
    final ageText = _pick(about, const ['年龄', '年齡', '年齢', 'age']);
    final ageNum = int.tryParse(
      RegExp(r'\d+').firstMatch(ageText)?.group(0) ?? '',
    );
    if (ageNum != null && ageNum >= 18 && ageNum <= 90) {
      parts.add('$ageNum岁');
    }
  }

  final debut = _pick(about, const [
    '出道', '出道年', '出道年份', '出道时间', 'デビュー', 'debut',
    'debut_year',
  ]);
  final debutYear = RegExp(r'(19|20)\d{2}').firstMatch(debut)?.group(0);
  if (debutYear != null) parts.add('$debutYear年出道');

  final height = _pick(about, const ['身高', 'height']);
  final heightNum = RegExp(r'\d{3}').firstMatch(height)?.group(0);
  if (heightNum != null) parts.add('${heightNum}cm');

  final measurements = _pick(about, const [
    '三围', '三圍', 'スリーサイズ', 'measurements',
  ]);
  if (measurements.isNotEmpty) {
    parts.add('三围 $measurements');
  } else {
    final bust = _pick(about, const ['胸围', '胸圍', 'バスト', 'bust']);
    final cup = _pick(about, const ['罩杯', 'カップ', 'cup']);
    if (bust.isNotEmpty) parts.add('胸围 $bust');
    if (cup.isNotEmpty) {
      parts.add(cup.toUpperCase().contains('罩杯') ? cup : '$cup罩杯');
    }
  }
  return parts.join(' · ');
}
