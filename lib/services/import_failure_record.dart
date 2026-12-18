import 'package:shared_preferences/shared_preferences.dart';

/// 最近一次「导入 / 首启装库」失败的落盘记录（2026-11-29
/// 失败可见化批）。
///
/// 起因：用户在真机上拿不到 MYTV/db 的日志文件（import_debug
/// .log / app.log 都打不开），导入失败只能靠猜。本记录把最近
/// 一次失败的中文原因存进 SharedPreferences（不走加密 Hive，
/// 安全存储异常时也能存取），管理页进页时直接展示——用户截
/// 图即可报障，不再依赖翻日志。英文异常原文只进定点日志，
/// 绝不进本记录：写入前一律过 [sanitizeImportFailureReason]。
class ImportFailureRecord {
  const ImportFailureRecord({
    required this.scopeZh,
    required this.reasonZh,
    required this.atMs,
  });

  /// 失败范围（中文）：内置站点装载 / 数据库导入。
  final String scopeZh;

  /// 中文失败原因（已清洗，绝不含英文异常原文）。
  final String reasonZh;

  /// 发生时间（毫秒时间戳）。
  final int atMs;

  DateTime get at => DateTime.fromMillisecondsSinceEpoch(atMs);
}

/// [ImportFailureRecord] 的存取口。全部方法 fail-soft：存取
/// 失败静默吞掉，绝不反过来把导入/启动流程带崩。
class ImportFailureStore {
  ImportFailureStore._();

  static const String scopeBundledLoad = '内置站点装载';
  static const String scopeImport = '数据库导入';

  static const String _keyScope = 'import_failure_scope_v1';
  static const String _keyReason = 'import_failure_reason_v1';
  static const String _keyAt = 'import_failure_at_v1';

  /// 用户手动清除过的失败指纹（范围+原因，2026-12-18 用户报
  /// 「失败记录我清除了，下次进入又出现了」定根）：清除本身
  /// 落盘了，但装载每次冷启重跑、同一次失败又重新 record
  /// 一条新时间戳记录，看着像没清掉。清除时把指纹记下，
  /// 同范围同原因的重复失败不再重记；原因变了（新失败）照
  /// 常记；该范围真正成功后指纹一并清掉，之后同原因再失
  /// 败算新失败重新可见。
  static const String _keyDismissedScope = 'import_failure_dismissed_scope_v1';
  static const String _keyDismissedReason =
      'import_failure_dismissed_reason_v1';

  /// 测试注入口：缺省走 SharedPreferences 本体。
  static Future<SharedPreferences> Function() preferencesProvider =
      SharedPreferences.getInstance;

  static Future<void> record({
    required String scopeZh,
    required String reasonZh,
  }) async {
    try {
      final prefs = await preferencesProvider();
      final reason = sanitizeImportFailureReason(reasonZh);
      // 用户清过同一次失败：重复触发不再重记（见指纹注释）。
      if (prefs.getString(_keyDismissedScope) == scopeZh &&
          prefs.getString(_keyDismissedReason) == reason) {
        return;
      }
      await prefs.setString(_keyScope, scopeZh);
      await prefs.setString(_keyReason, reason);
      await prefs.setInt(_keyAt, DateTime.now().millisecondsSinceEpoch);
    } catch (_) {
      // 记录存不下不反噬主流程。
    }
  }

  static Future<ImportFailureRecord?> read() async {
    try {
      final prefs = await preferencesProvider();
      final scope = prefs.getString(_keyScope);
      final reason = prefs.getString(_keyReason);
      if (scope == null || reason == null || reason.isEmpty) return null;
      return ImportFailureRecord(
        scopeZh: scope,
        reasonZh: reason,
        atMs: prefs.getInt(_keyAt) ?? 0,
      );
    } catch (_) {
      return null;
    }
  }

  /// 用户手动清除：删记录并记下指纹，同一次失败重复触发
  /// 不再重记（新原因照常记）。
  static Future<void> clear() async {
    try {
      final prefs = await preferencesProvider();
      final scope = prefs.getString(_keyScope);
      final reason = prefs.getString(_keyReason);
      if (scope != null && reason != null && reason.isNotEmpty) {
        await prefs.setString(_keyDismissedScope, scope);
        await prefs.setString(_keyDismissedReason, reason);
      }
      await prefs.remove(_keyScope);
      await prefs.remove(_keyReason);
      await prefs.remove(_keyAt);
    } catch (_) {}
  }

  /// 只清指定范围的记录：某范围成功后清掉它自己的旧失败，
  /// 不误清另一个范围还没解决的失败。成功同时清掉该范围的
  /// 清除指纹——之后同原因再失败是新失败，要重新可见。
  static Future<void> clearIfScope(String scopeZh) async {
    try {
      final prefs = await preferencesProvider();
      if (prefs.getString(_keyScope) == scopeZh) {
        await prefs.remove(_keyScope);
        await prefs.remove(_keyReason);
        await prefs.remove(_keyAt);
      }
      if (prefs.getString(_keyDismissedScope) == scopeZh) {
        await prefs.remove(_keyDismissedScope);
        await prefs.remove(_keyDismissedReason);
      }
    } catch (_) {}
  }
}

/// 把一条失败原因收敛成能直接给用户看的中文：
///
/// - 已经是中文的定版文案原样保留（只剥掉 `StateError:` /
///   `Bad state:` 这类异常类名前缀）；
/// - 认得出的英文异常（编码错、文件系统错、SQLite 错）换成
///   对应的中文说法；
/// - 整句没有一个中文字符的，一律换成总括中文句——英文异常
///   原文绝不透到界面与本记录里（原文仍在定点日志中留痕）。
String sanitizeImportFailureReason(String raw) {
  var text = raw.trim();
  if (text.isEmpty) return '导入失败，现有数据库没有改动';
  text = text.split('\n').first.trim();
  if (text.isEmpty) return '导入失败，现有数据库没有改动';
  if (text.contains('FormatException') ||
      text.contains('utf-8') ||
      text.contains('UTF-8') ||
      text.contains('Unexpected extension byte') ||
      text.contains('Unfinished UTF-8')) {
    return '文件内容有损坏或编码不对，导入已停止（现有数据库没有改动）';
  }
  if (text.contains('FileSystemException') ||
      text.contains('PathNotFoundException') ||
      text.contains('No space left') ||
      text.contains('errno = 28')) {
    return '文件读写失败（可能是存储空间不足或文件正被占用），现有数据库没有改动';
  }
  if (text.contains('SqliteException') || text.contains('DatabaseException')) {
    return '数据库文件有问题或已损坏，导入已停止（现有数据库没有改动）';
  }
  text = text.replaceFirst(
    RegExp(r'^(StateError|Bad state|Exception|Error):\s*'),
    '',
  );
  if (!RegExp(r'[\u4e00-\u9fff]').hasMatch(text)) {
    return '导入失败，现有数据库没有改动';
  }
  return text;
}
