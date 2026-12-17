import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// 个人分发包鉴权标识（兼容路）：2026-12-17 用户令恢复原方式
/// ——打开软件自动注册鉴权、机器人只下载官方签名整包，不再
/// 机器人签名出个人包。本文件只为已装个人包保留首启免输入
/// claim 兼容，不作主口径，新包不再注入个人标识。
///
/// 注入位置：APK Signing Block 自定义 ID-Value 对（Walle 渠道包同理）。
/// v2/v3 签名摘要只覆盖条目区、中央目录与 EOCD（CD 偏移按签名块
/// 起点修正），签名块内未知 ID 对不参与摘要，注入后正式签名不失效、
/// 不用重签、覆盖安装照常。服务端 tools/tg_auth_worker/worker.js
/// 的 injectPackageAuth 与本文件同口径，ID 两边必须一致。
///
/// 标识内容 JSON：v=1、token=服务端签名个人令牌、tg=TG 号、
/// ver=版本 tag、exp=令牌过期秒。令牌本身服务端签发、一次性
/// nonce + 绑 TG 号，壳首启原样交 /bind/claim-package 验签绑设备，
/// 提取标识转发等同转发个人包，绑过设备后他机 claim 明示已绑定。
///
/// v2（2026-12-17 用户令本人证书分发）增 cert_id=本人证书编号、
/// cert_fp=本人证书 SHA256 hex、core=云端按 cert_fp 派生生成的
/// ZKA1 核心 blob 的 base64。领取包由本人证书签名，鉴权门
/// （auth_gate.dart）官方/预设100核心解不开时校验 cert_fp 等于
/// 自身签名且 core 能解开才放行。
const int kPackageAuthBlockId = 0x48534A51; // 'HSJQ'

const _sigBlockMagic = 'APK Sig Block 42';

/// 从 APK 尾部字节解析个人标识。tail 须含 EOCD 与签名块（读文件
/// 最后若干 MB 即可）；fileSize 为 APK 全长（tail 起始偏移 =
/// fileSize - tail.length）。解析不出/无标识回 null，不抛错——
/// 普通包（频道/GitHub 直下）没有标识，照常走填注册 ID。
Map<String, dynamic>? parsePackageAuth(Uint8List tail, int fileSize) {
  final tailStart = fileSize - tail.length;
  final bd = ByteData.sublistView(tail);
  // EOCD：签名 0x06054b50，从尾往前找（注释最长 64KiB）。
  var eocd = -1;
  final minPos = tail.length > 22 + 65536 ? tail.length - 22 - 65536 : 0;
  for (var i = tail.length - 22; i >= minPos; i--) {
    if (bd.getUint32(i, Endian.little) == 0x06054b50 &&
        i + 22 + bd.getUint16(i + 20, Endian.little) == tail.length) {
      eocd = i;
      break;
    }
  }
  if (eocd < 0) return null;
  final cdOffset = bd.getUint32(eocd + 16, Endian.little);
  // 签名块 footer 紧贴中央目录前：[uint64 size][magic 16]。
  final footer = cdOffset - 24 - tailStart;
  if (footer < 0 || footer + 24 > tail.length) return null;
  final magic = ascii.decode(
    tail.sublist(footer + 8, footer + 24),
    allowInvalid: true,
  );
  if (magic != _sigBlockMagic) return null;
  final blockSize = bd.getUint64(footer, Endian.little);
  final blockStart = cdOffset - blockSize - 8;
  final pairsStart = blockStart + 8 - tailStart;
  final pairsEnd = footer; // footer 前即 pairs 区末尾
  if (pairsStart < 0 || pairsStart > pairsEnd) return null;
  var pos = pairsStart;
  while (pos + 12 <= pairsEnd) {
    final pairLen = bd.getUint64(pos, Endian.little);
    if (pairLen < 4 || pos + 8 + pairLen > pairsEnd) return null;
    final id = bd.getUint32(pos + 8, Endian.little);
    if (id == kPackageAuthBlockId) {
      try {
        final text = utf8.decode(tail.sublist(pos + 12, pos + 8 + pairLen));
        final decoded = jsonDecode(text);
        // v1 靠 token 认个人包；v2 本人证书包另带 cert_fp+core，
        // 任一齐全即认（真伪不在这里判：token 交服务端验签、
        // core 交鉴权门按自身签名试解，伪造标识过不了那两关）。
        if (decoded is Map<String, dynamic> &&
            ((decoded['token'] is String &&
                    (decoded['token'] as String).isNotEmpty) ||
                (decoded['cert_fp'] is String &&
                    (decoded['cert_fp'] as String).isNotEmpty &&
                    decoded['core'] is String &&
                    (decoded['core'] as String).isNotEmpty))) {
          return decoded;
        }
      } catch (_) {
        return null;
      }
      return null;
    }
    pos += 8 + pairLen;
  }
  return null;
}

/// 读本机安装包（sourceDir）尾部解析个人标识。只读最后 4MiB：
/// 签名块（v2/v3 签名+lineage+个人标识）与中央目录都在尾部，
/// 614 站点库等条目区不碰。读不到回 null 不挡鉴权。
Future<Map<String, dynamic>?> readOwnPackageAuth(String apkPath) async {
  if (apkPath.isEmpty) return null;
  RandomAccessFile? raf;
  try {
    final file = File(apkPath);
    final size = await file.length();
    if (size <= 0) return null;
    const tailMax = 4 * 1024 * 1024;
    final tailLen = size < tailMax ? size : tailMax;
    raf = await file.open();
    await raf.setPosition(size - tailLen);
    final tail = await raf.read(tailLen);
    return parsePackageAuth(tail, size);
  } catch (_) {
    return null;
  } finally {
    await raf?.close();
  }
}
