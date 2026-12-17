import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

/// 蓝光 ISO 支持：ISO9660 目录解析 → BDMV/STREAM 主片（最大
/// m2ts）→ 本地 Range 代理喂播放器点播。
///
/// BD-J 互动菜单本体是 Java ME 程序（BDMV/BDJO + JAR），安卓
/// 无 BD-J 运行时、FongMi 的 BD-J 模块亦为专有实现，菜单执行
/// 落不了；替代口径：检出 BD-J 结构并直达主片播放（与多数
/// 播放器「跳过菜单播主片」一致），报告写清。
class IsoEntry {
  const IsoEntry({
    required this.path,
    required this.extent,
    required this.size,
    required this.isDirectory,
  });

  final String path;

  /// 起始逻辑块（2048 字节/块）。
  final int extent;
  final int size;
  final bool isDirectory;

  int get byteOffset => extent * 2048;
}

class BlurayIsoInfo {
  const BlurayIsoInfo({
    required this.entries,
    required this.mainFeature,
    required this.hasBdJ,
    required this.streams,
  });

  final List<IsoEntry> entries;

  /// 主片（最大 m2ts），无蓝光结构时为 null。
  final IsoEntry? mainFeature;
  final bool hasBdJ;
  final List<IsoEntry> streams;
}

class BlurayIso {
  BlurayIso._();

  static const sectorSize = 2048;

  /// 解析 ISO9660 主卷描述符与目录树（文件随机读，不整载内存）。
  static Future<BlurayIsoInfo> inspect(String isoPath) async {
    final file = File(isoPath);
    final raf = await file.open();
    try {
      final length = await raf.length();
      if (length < 17 * sectorSize) {
        throw StateError('文件太小，不是 ISO 镜像');
      }
      // 主卷描述符在 16 号扇区：type=1, id=CD001。
      await raf.setPosition(16 * sectorSize);
      final pvd = await raf.read(sectorSize);
      if (pvd.length < 190 ||
          pvd[0] != 1 ||
          String.fromCharCodes(pvd.sublist(1, 6)) != 'CD001') {
        throw StateError(
          '不是 ISO9660 镜像（纯 UDF 蓝光镜像暂不支持目录解析）',
        );
      }
      // 根目录记录在 PVD 156 偏移，34 字节。
      final root = _parseRecord(pvd, 156, '');
      if (root == null) throw StateError('ISO 根目录记录损坏');
      final entries = <IsoEntry>[];
      await _walk(raf, root, '', entries, depth: 0);
      final streams = entries
          .where(
            (e) =>
                !e.isDirectory &&
                e.path.toUpperCase().contains('BDMV/STREAM/') &&
                e.path.toUpperCase().endsWith('.M2TS'),
          )
          .toList()
        ..sort((a, b) => b.size.compareTo(a.size));
      final hasBdJ = entries.any(
        (e) =>
            e.path.toUpperCase().contains('BDMV/BDJO/') ||
            e.path.toUpperCase().contains('BDMV/JAR/'),
      );
      return BlurayIsoInfo(
        entries: entries,
        mainFeature: streams.isEmpty ? null : streams.first,
        hasBdJ: hasBdJ,
        streams: streams,
      );
    } finally {
      await raf.close();
    }
  }

  static Future<void> _walk(
    RandomAccessFile raf,
    IsoEntry dir,
    String prefix,
    List<IsoEntry> out, {
    required int depth,
  }) async {
    if (depth > 8) return;
    await raf.setPosition(dir.byteOffset);
    final bytes = await raf.read(dir.size);
    var offset = 0;
    while (offset < bytes.length) {
      final recordLength = bytes[offset];
      if (recordLength == 0) {
        // 跳到下一扇区边界。
        offset = (offset ~/ sectorSize + 1) * sectorSize;
        continue;
      }
      if (offset + recordLength > bytes.length) break;
      final entry = _parseRecord(bytes, offset, prefix);
      offset += recordLength;
      if (entry == null) continue;
      final name = entry.path.split('/').last;
      if (name == '.' || name == '..' || name.isEmpty) continue;
      out.add(entry);
      if (entry.isDirectory) {
        await _walk(raf, entry, entry.path, out, depth: depth + 1);
      }
    }
  }

  static IsoEntry? _parseRecord(Uint8List bytes, int offset, String prefix) {
    if (offset + 34 > bytes.length) return null;
    final recordLength = bytes[offset];
    if (recordLength < 34 || offset + recordLength > bytes.length) {
      return null;
    }
    final data = ByteData.sublistView(bytes);
    final extent = data.getUint32(offset + 2, Endian.little);
    final size = data.getUint32(offset + 10, Endian.little);
    final flags = bytes[offset + 25];
    final nameLength = bytes[offset + 32];
    if (offset + 33 + nameLength > bytes.length) return null;
    final nameBytes = bytes.sublist(offset + 33, offset + 33 + nameLength);
    String name;
    if (nameLength == 1 && nameBytes[0] == 0) {
      name = '.';
    } else if (nameLength == 1 && nameBytes[0] == 1) {
      name = '..';
    } else {
      name = String.fromCharCodes(nameBytes);
      // ISO9660 版本后缀 ;1 去掉。
      final semi = name.lastIndexOf(';');
      if (semi > 0) name = name.substring(0, semi);
      if (name.endsWith('.')) name = name.substring(0, name.length - 1);
    }
    final path = prefix.isEmpty ? name : '$prefix/$name';
    return IsoEntry(
      path: path,
      extent: extent,
      size: size,
      isDirectory: flags & 0x02 != 0,
    );
  }

  /// 主片本地 Range 代理：回 loopback URL 直接喂播放器。
  /// 同一 ISO+主片复用同一服务，进程内常驻（点播口径）。
  static final _servers = <String, Future<String>>{};

  static Future<String> mainFeaturePlayUrl(String isoPath) {
    return _servers.putIfAbsent(isoPath, () async {
      final info = await inspect(isoPath);
      final main = info.mainFeature;
      if (main == null) {
        throw StateError('ISO 里没找到蓝光主片（BDMV/STREAM/*.m2ts）');
      }
      return serveEntry(isoPath, main);
    });
  }

  /// 把 ISO 内某个文件条目以 HTTP Range 形式供出。
  static Future<String> serveEntry(String isoPath, IsoEntry entry) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      try {
        await _serveRange(request, isoPath, entry);
      } catch (_) {
        try {
          request.response.statusCode = HttpStatus.internalServerError;
          await request.response.close();
        } catch (_) {}
      }
    });
    final name = entry.path.split('/').last;
    return 'http://127.0.0.1:${server.port}/${Uri.encodeComponent(name)}';
  }

  static Future<void> _serveRange(
    HttpRequest request,
    String isoPath,
    IsoEntry entry,
  ) async {
    final response = request.response;
    var start = 0;
    var end = entry.size - 1;
    final range = request.headers.value(HttpHeaders.rangeHeader);
    if (range != null) {
      final match = RegExp(r'bytes=(\d*)-(\d*)').firstMatch(range);
      if (match != null) {
        if (match.group(1)!.isNotEmpty) {
          start = int.parse(match.group(1)!);
        }
        if (match.group(2)!.isNotEmpty) {
          end = int.parse(match.group(2)!);
        } else if (match.group(1)!.isEmpty && match.group(2)!.isNotEmpty) {
          start = entry.size - int.parse(match.group(2)!);
          end = entry.size - 1;
        }
      }
    }
    if (start < 0) start = 0;
    if (end >= entry.size) end = entry.size - 1;
    if (start > end) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes */${entry.size}',
      );
      await response.close();
      return;
    }
    response.statusCode = range == null
        ? HttpStatus.ok
        : HttpStatus.partialContent;
    response.headers
      ..set(HttpHeaders.acceptRangesHeader, 'bytes')
      ..set(HttpHeaders.contentTypeHeader, 'video/mp2t')
      ..set(HttpHeaders.contentLengthHeader, end - start + 1);
    if (range != null) {
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/${entry.size}',
      );
    }
    if (request.method == 'HEAD') {
      await response.close();
      return;
    }
    response.bufferOutput = false;
    final raf = await File(isoPath).open();
    try {
      await raf.setPosition(entry.byteOffset + start);
      var remaining = end - start + 1;
      while (remaining > 0) {
        final chunk = await raf.read(
          remaining > 262144 ? 262144 : remaining,
        );
        if (chunk.isEmpty) break;
        response.add(chunk);
        remaining -= chunk.length;
      }
    } finally {
      await raf.close();
    }
    await response.close();
  }
}
