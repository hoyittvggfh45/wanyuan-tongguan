import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

/// Thunder 等价点播引擎（纯 Dart 自研）：磁力/种子（BT tracker +
/// peer wire + BEP9 元数据）、FTP、ED2K，统一转本地 HTTP Range
/// 代理喂咱们播放器（详情页内播，不进直播区、不跳外部）。
/// 与 115/PikPak 离线并存：离线走网盘，这里是本机 P2P 直下直播。
/// 数据落临时缓存文件，边下边播、按播放位置优先下窗口内分片。

// ---------------------------------------------------------------- bencode
Object? bdecode(Uint8List bytes, [int offset = 0]) =>
    _BReader(bytes, offset).read();

class _BReader {
  _BReader(this.bytes, this.pos);
  final Uint8List bytes;
  int pos;

  Object? read() {
    if (pos >= bytes.length) throw const FormatException('bencode 截断');
    final c = bytes[pos];
    if (c == 0x69) {
      // i<整数>e
      final end = bytes.indexOf(0x65, pos);
      final value = int.parse(String.fromCharCodes(bytes.sublist(pos + 1, end)));
      pos = end + 1;
      return value;
    }
    if (c == 0x6c || c == 0x64) {
      pos++;
      if (c == 0x6c) {
        final list = <Object?>[];
        while (bytes[pos] != 0x65) {
          list.add(read());
        }
        pos++;
        return list;
      }
      final map = <String, Object?>{};
      while (bytes[pos] != 0x65) {
        final key = read();
        map[String.fromCharCodes(key as Uint8List)] = read();
      }
      pos++;
      return map;
    }
    // <长度>:<字节>
    final colon = bytes.indexOf(0x3a, pos);
    final length = int.parse(String.fromCharCodes(bytes.sublist(pos, colon)));
    final start = colon + 1;
    pos = start + length;
    return Uint8List.sublistView(bytes, start, start + length);
  }
}

Uint8List bencode(Object? value) {
  final out = BytesBuilder();
  void write(Object? v) {
    if (v is int) {
      out.add('i${v}e'.codeUnits);
    } else if (v is Uint8List) {
      out.add('${v.length}:'.codeUnits);
      out.add(v);
    } else if (v is String) {
      write(Uint8List.fromList(utf8.encode(v)));
    } else if (v is List) {
      out.addByte(0x6c);
      for (final item in v) {
        write(item);
      }
      out.addByte(0x65);
    } else if (v is Map) {
      out.addByte(0x64);
      final keys = v.keys.map((k) => k.toString()).toList()..sort();
      for (final key in keys) {
        write(key);
        write(v[key]);
      }
      out.addByte(0x65);
    }
  }

  write(value);
  return out.toBytes();
}

// ---------------------------------------------------------------- 链接解析
class MagnetLink {
  const MagnetLink({
    required this.infoHash,
    required this.trackers,
    this.name = '',
  });

  final Uint8List infoHash;
  final List<String> trackers;
  final String name;

  String get infoHashHex =>
      infoHash.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}

Uint8List? _parseInfoHash(String xt) {
  final value = xt.toLowerCase().replaceFirst('urn:btih:', '');
  if (RegExp(r'^[0-9a-f]{40}$').hasMatch(value)) {
    return Uint8List.fromList([
      for (var i = 0; i < 40; i += 2)
        int.parse(value.substring(i, i + 2), radix: 16),
    ]);
  }
  if (RegExp(r'^[a-z2-7]{32}$').hasMatch(value)) {
    // base32
    const alphabet = 'abcdefghijklmnopqrstuvwxyz234567';
    var bits = 0;
    var acc = 0;
    final out = <int>[];
    for (final ch in value.split('')) {
      acc = (acc << 5) | alphabet.indexOf(ch);
      bits += 5;
      if (bits >= 8) {
        bits -= 8;
        out.add((acc >> bits) & 0xff);
      }
    }
    return Uint8List.fromList(out);
  }
  return null;
}

MagnetLink? parseMagnet(String url) {
  if (!url.toLowerCase().startsWith('magnet:?')) return null;
  final uri = Uri.parse(url);
  Uint8List? hash;
  final trackers = <String>[];
  var name = '';
  uri.queryParametersAll.forEach((key, values) {
    for (final value in values) {
      if (key == 'xt' && hash == null) hash = _parseInfoHash(value);
      if (key == 'tr') trackers.add(value);
      if (key == 'dn') name = value;
    }
  });
  if (hash == null) return null;
  return MagnetLink(infoHash: hash!, trackers: trackers, name: name);
}

/// thunder:// 是 base64('AA' + 真地址 + 'ZZ')。
String? decodeThunderUrl(String url) {
  if (!url.toLowerCase().startsWith('thunder://')) return null;
  try {
    final decoded = utf8.decode(
      base64.decode(url.substring('thunder://'.length).trim()),
    );
    if (decoded.startsWith('AA') && decoded.endsWith('ZZ')) {
      return decoded.substring(2, decoded.length - 2);
    }
  } catch (_) {}
  return null;
}

class Ed2kLink {
  const Ed2kLink({
    required this.name,
    required this.size,
    required this.hashHex,
    this.sources = const [],
  });

  final String name;
  final int size;
  final String hashHex;
  final List<String> sources;
}

Ed2kLink? parseEd2k(String url) {
  // ed2k://|file|<名>|<大小>|<hash>|[/|sources,ip:port,...|]/
  final match = RegExp(
    r'^ed2k://\|file\|([^|]+)\|(\d+)\|([0-9a-fA-F]{32})\|',
  ).firstMatch(url);
  if (match == null) return null;
  final sources = <String>[];
  final srcMatch = RegExp(r'\|sources,([^|]+)\|').firstMatch(url);
  if (srcMatch != null) {
    sources.addAll(
      srcMatch.group(1)!.split(',').where((s) => s.contains(':')),
    );
  }
  return Ed2kLink(
    name: Uri.decodeComponent(match.group(1)!),
    size: int.parse(match.group(2)!),
    hashHex: match.group(3)!.toLowerCase(),
    sources: sources,
  );
}

bool isThunderPlayableUrl(String url) {
  final lower = url.toLowerCase();
  return lower.startsWith('magnet:') ||
      lower.startsWith('ed2k://') ||
      lower.startsWith('ftp://') ||
      lower.startsWith('thunder://') ||
      lower.endsWith('.torrent') ||
      lower.endsWith('.iso');
}

// ---------------------------------------------------------------- 种子元数据
class TorrentFileEntry {
  const TorrentFileEntry({
    required this.path,
    required this.length,
    required this.offset,
  });

  final String path;
  final int length;

  /// 在全种子字节流中的偏移。
  final int offset;
}

class TorrentMeta {
  const TorrentMeta({
    required this.infoHash,
    required this.name,
    required this.pieceLength,
    required this.pieceHashes,
    required this.files,
    required this.trackers,
  });

  final Uint8List infoHash;
  final String name;
  final int pieceLength;
  final Uint8List pieceHashes;
  final List<TorrentFileEntry> files;
  final List<String> trackers;

  int get totalLength => files.fold(0, (sum, f) => sum + f.length);
  int get pieceCount => pieceHashes.length ~/ 20;

  /// 主文件：最大的视频文件，没有就最大文件。
  TorrentFileEntry get mainFile {
    const videoExt = ['.mp4', '.mkv', '.avi', '.mov', '.ts', '.m2ts', '.wmv', '.flv', '.webm'];
    final videos = files.where(
      (f) => videoExt.any((ext) => f.path.toLowerCase().endsWith(ext)),
    );
    final pool = videos.isEmpty ? files : videos;
    return pool.reduce((a, b) => a.length >= b.length ? a : b);
  }

  static TorrentMeta fromInfoDict(
    Map<String, Object?> info,
    Uint8List infoHash, {
    List<String> trackers = const [],
  }) {
    String text(Object? v) =>
        v is Uint8List ? utf8.decode(v, allowMalformed: true) : '';
    final name = text(info['name.utf-8'] ?? info['name']);
    final pieceLength = info['piece length'] as int;
    final pieces = info['pieces'] as Uint8List;
    final files = <TorrentFileEntry>[];
    var offset = 0;
    final fileList = info['files'];
    if (fileList is List) {
      for (final row in fileList) {
        final map = row as Map<String, Object?>;
        final length = map['length'] as int;
        final pathParts = (map['path.utf-8'] ?? map['path']) as List;
        final path = pathParts.map(text).join('/');
        files.add(
          TorrentFileEntry(path: path, length: length, offset: offset),
        );
        offset += length;
      }
    } else {
      files.add(
        TorrentFileEntry(
          path: name,
          length: info['length'] as int,
          offset: 0,
        ),
      );
    }
    return TorrentMeta(
      infoHash: infoHash,
      name: name,
      pieceLength: pieceLength,
      pieceHashes: pieces,
      files: files,
      trackers: trackers,
    );
  }

  static TorrentMeta parseTorrentBytes(Uint8List bytes) {
    final root = bdecode(bytes) as Map<String, Object?>;
    final info = root['info'] as Map<String, Object?>;
    final infoBytes = bencode(info);
    final hash = Uint8List.fromList(crypto.sha1.convert(infoBytes).bytes);
    final trackers = <String>[];
    String text(Object? v) =>
        v is Uint8List ? utf8.decode(v, allowMalformed: true) : '';
    if (root['announce'] != null) trackers.add(text(root['announce']));
    final announceList = root['announce-list'];
    if (announceList is List) {
      for (final tier in announceList) {
        if (tier is List) trackers.addAll(tier.map(text));
      }
    }
    return fromInfoDict(info, hash, trackers: trackers);
  }
}

const _defaultTrackers = [
  'udp://tracker.opentrackr.org:1337/announce',
  'udp://open.stealth.si:80/announce',
  'udp://tracker.torrent.eu.org:451/announce',
  'https://tracker.tamersunion.org/announce',
  'http://tracker.opentrackr.org:1337/announce',
];

// ---------------------------------------------------------------- BT 引擎
class _Peer {
  _Peer(this.socket);
  final Socket socket;
  bool choked = true;
  bool interestedSent = false;
  Uint8List? bitfield;
  int metadataSize = 0;
  int utMetadataId = 0;
  final buffer = BytesBuilder();
  final pendingBlocks = <String>{};
  bool dead = false;
}

class BtSession {
  BtSession(this.meta, this.cacheFile);

  final TorrentMeta meta;
  final File cacheFile;
  final _peers = <_Peer>[];
  final _have = <int>{};
  final _requested = <int>{};
  final _waiters = <int, List<Completer<void>>>{};
  RandomAccessFile? _raf;
  Future<void> _writeChain = Future.value();
  int priorityPiece = 0;
  final bool _stopped = false;

  static final _peerId = () {
    final random = Random.secure();
    final id = Uint8List(20);
    id.setRange(0, 8, '-HM1210-'.codeUnits);
    for (var i = 8; i < 20; i++) {
      id[i] = 48 + random.nextInt(10);
    }
    return id;
  }();

  int pieceSize(int index) {
    final start = index * meta.pieceLength;
    return min(meta.pieceLength, meta.totalLength - start);
  }

  Future<void> start() async {
    await cacheFile.parent.create(recursive: true);
    if (!await cacheFile.exists()) {
      final raf = await cacheFile.open(mode: FileMode.write);
      await raf.truncate(meta.totalLength);
      await raf.close();
    }
    _raf = await cacheFile.open(mode: FileMode.append);
    unawaited(_announceLoop());
  }

  Future<void> _announceLoop() async {
    while (!_stopped) {
      final peers = await announcePeers(
        infoHash: meta.infoHash,
        trackers: [...meta.trackers, ..._defaultTrackers],
        peerId: _peerId,
        left: meta.totalLength,
      );
      for (final peer in peers) {
        if (_peers.length >= 40) break;
        unawaited(_connectPeer(peer.$1, peer.$2));
      }
      await Future<void>.delayed(const Duration(minutes: 5));
    }
  }

  Future<void> _connectPeer(String host, int port) async {
    Socket socket;
    try {
      socket = await Socket.connect(
        host,
        port,
        timeout: const Duration(seconds: 8),
      );
    } catch (_) {
      return;
    }
    final peer = _Peer(socket);
    _peers.add(peer);
    // 握手：pstrlen + pstr + reserved(扩展位) + infohash + peerid
    final handshake = BytesBuilder()
      ..addByte(19)
      ..add('BitTorrent protocol'.codeUnits)
      ..add([0, 0, 0, 0, 0, 0x10, 0, 0])
      ..add(meta.infoHash)
      ..add(_peerId);
    socket.add(handshake.toBytes());
    var handshaken = false;
    try {
      await for (final chunk in socket) {
        peer.buffer.add(chunk);
        var bytes = peer.buffer.toBytes();
        if (!handshaken) {
          if (bytes.length < 68) continue;
          if (bytes[0] != 19) break;
          bytes = Uint8List.sublistView(bytes, 68);
          handshaken = true;
          _sendMessage(peer, 2, const []); // interested
          peer.interestedSent = true;
          // 扩展握手（BEP10）
          final ext = bencode({
            'm': {'ut_metadata': 1},
          });
          _sendMessage(peer, 20, [0, ...ext]);
        }
        // 逐条解析消息
        while (bytes.length >= 4) {
          final length = ByteData.sublistView(bytes).getUint32(0);
          if (length == 0) {
            bytes = Uint8List.sublistView(bytes, 4);
            continue;
          }
          if (bytes.length < 4 + length) break;
          final id = bytes[4];
          final payload = Uint8List.sublistView(bytes, 5, 4 + length);
          bytes = Uint8List.sublistView(bytes, 4 + length);
          _onMessage(peer, id, payload);
        }
        peer.buffer.clear();
        peer.buffer.add(bytes);
      }
    } catch (_) {}
    peer.dead = true;
    _peers.remove(peer);
    // 该 peer 未完成的块释放回池。
    _requested.removeAll(
      peer.pendingBlocks.map((k) => int.parse(k.split(':').first)),
    );
    try {
      socket.destroy();
    } catch (_) {}
  }

  void _sendMessage(_Peer peer, int id, List<int> payload) {
    final out = BytesBuilder();
    final length = payload.length + 1;
    out.add([
      (length >> 24) & 0xff,
      (length >> 16) & 0xff,
      (length >> 8) & 0xff,
      length & 0xff,
      id,
    ]);
    out.add(payload);
    try {
      peer.socket.add(out.toBytes());
    } catch (_) {}
  }

  void _onMessage(_Peer peer, int id, Uint8List payload) {
    switch (id) {
      case 0: // choke
        peer.choked = true;
      case 1: // unchoke
        peer.choked = false;
        _pumpRequests(peer);
      case 4: // have
        final index = ByteData.sublistView(payload).getUint32(0);
        peer.bitfield ??= Uint8List((meta.pieceCount + 7) ~/ 8);
        if (index < meta.pieceCount) {
          peer.bitfield![index >> 3] |= 0x80 >> (index & 7);
        }
        _pumpRequests(peer);
      case 5: // bitfield
        peer.bitfield = Uint8List.fromList(payload);
        _pumpRequests(peer);
      case 7: // piece
        final data = ByteData.sublistView(payload);
        final index = data.getUint32(0);
        final begin = data.getUint32(4);
        final block = Uint8List.sublistView(payload, 8);
        peer.pendingBlocks.remove('$index:$begin');
        unawaited(_storeBlock(index, begin, block, peer));
      case 20: // 扩展消息（元数据在磁力会话里处理，这里忽略）
        break;
    }
  }

  bool _peerHas(_Peer peer, int index) {
    final bf = peer.bitfield;
    if (bf == null || (index >> 3) >= bf.length) return false;
    return bf[index >> 3] & (0x80 >> (index & 7)) != 0;
  }

  void _pumpRequests(_Peer peer) {
    if (peer.choked || peer.dead) return;
    // 优先窗口：播放位置起 64 片，其次顺序补。
    final order = <int>[
      for (var i = priorityPiece;
          i < min(meta.pieceCount, priorityPiece + 64);
          i++)
        i,
      for (var i = 0; i < meta.pieceCount; i++) i,
    ];
    for (final index in order) {
      if (peer.pendingBlocks.length >= 8) return;
      if (_have.contains(index) || _requested.contains(index)) continue;
      if (!_peerHas(peer, index)) continue;
      _requested.add(index);
      final size = pieceSize(index);
      for (var begin = 0; begin < size; begin += 16384) {
        final blockLength = min(16384, size - begin);
        peer.pendingBlocks.add('$index:$begin');
        final payload = ByteData(12)
          ..setUint32(0, index)
          ..setUint32(4, begin)
          ..setUint32(8, blockLength);
        _sendMessage(peer, 6, payload.buffer.asUint8List());
      }
    }
  }

  final _pieceBuffers = <int, Map<int, Uint8List>>{};

  Future<void> _storeBlock(
    int index,
    int begin,
    Uint8List block,
    _Peer peer,
  ) async {
    final blocks = _pieceBuffers.putIfAbsent(index, () => {});
    blocks[begin] = Uint8List.fromList(block);
    final size = pieceSize(index);
    var got = 0;
    for (final b in blocks.values) {
      got += b.length;
    }
    if (got < size) {
      _pumpRequests(peer);
      return;
    }
    final piece = Uint8List(size);
    blocks.forEach((offset, data) {
      piece.setRange(offset, offset + data.length, data);
    });
    _pieceBuffers.remove(index);
    _requested.remove(index);
    final digest = crypto.sha1.convert(piece).bytes;
    final expected = meta.pieceHashes.sublist(index * 20, index * 20 + 20);
    if (!_bytesEqual(digest, expected)) {
      // 坏片丢弃重下。
      for (final p in _peers) {
        _pumpRequests(p);
      }
      return;
    }
    _writeChain = _writeChain.then((_) async {
      await _raf?.setPosition(index * meta.pieceLength);
      await _raf?.writeFrom(piece);
      await _raf?.flush();
    });
    await _writeChain;
    _have.add(index);
    final waiters = _waiters.remove(index) ?? const [];
    for (final waiter in waiters) {
      if (!waiter.isCompleted) waiter.complete();
    }
    for (final p in _peers) {
      _pumpRequests(p);
    }
  }

  static bool _bytesEqual(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// 等某片下好（超时抛错，播放器侧会重试 Range 请求）。
  Future<void> waitPiece(int index, {Duration timeout = const Duration(seconds: 60)}) async {
    if (_have.contains(index)) return;
    priorityPiece = index;
    for (final peer in _peers) {
      _pumpRequests(peer);
    }
    final completer = Completer<void>();
    _waiters.putIfAbsent(index, () => []).add(completer);
    await completer.future.timeout(timeout);
  }

  /// 读主文件 [start, end] 区间（等片齐）。
  Future<Uint8List> readRange(int start, int end) async {
    final file = meta.mainFile;
    final absoluteStart = file.offset + start;
    final absoluteEnd = file.offset + end;
    final firstPiece = absoluteStart ~/ meta.pieceLength;
    final lastPiece = absoluteEnd ~/ meta.pieceLength;
    for (var piece = firstPiece; piece <= lastPiece; piece++) {
      await waitPiece(piece);
    }
    final raf = await cacheFile.open();
    try {
      await raf.setPosition(absoluteStart);
      return await raf.read(absoluteEnd - absoluteStart + 1);
    } finally {
      await raf.close();
    }
  }
}

/// tracker announce（HTTP + UDP BEP15），回 (host, port) 列表。
Future<List<(String, int)>> announcePeers({
  required Uint8List infoHash,
  required List<String> trackers,
  required Uint8List peerId,
  required int left,
}) async {
  final peers = <(String, int)>{};
  final jobs = <Future<void>>[];
  for (final tracker in trackers.take(12)) {
    jobs.add(() async {
      try {
        if (tracker.startsWith('udp://')) {
          peers.addAll(
            await _announceUdp(tracker, infoHash, peerId, left),
          );
        } else if (tracker.startsWith('http')) {
          peers.addAll(
            await _announceHttp(tracker, infoHash, peerId, left),
          );
        }
      } catch (_) {}
    }());
  }
  await Future.wait(jobs).timeout(
    const Duration(seconds: 15),
    onTimeout: () => const [],
  );
  return peers.toList();
}

List<(String, int)> _parseCompactPeers(Uint8List bytes) {
  final peers = <(String, int)>[];
  for (var i = 0; i + 6 <= bytes.length; i += 6) {
    final host = '${bytes[i]}.${bytes[i + 1]}.${bytes[i + 2]}.${bytes[i + 3]}';
    final port = (bytes[i + 4] << 8) | bytes[i + 5];
    if (port > 0) peers.add((host, port));
  }
  return peers;
}

Future<List<(String, int)>> _announceHttp(
  String tracker,
  Uint8List infoHash,
  Uint8List peerId,
  int left,
) async {
  String pct(Uint8List bytes) => bytes
      .map((b) => '%${b.toRadixString(16).padLeft(2, '0')}')
      .join();
  final separator = tracker.contains('?') ? '&' : '?';
  final url =
      '$tracker${separator}info_hash=${pct(infoHash)}&peer_id=${pct(peerId)}'
      '&port=6881&uploaded=0&downloaded=0&left=$left&compact=1&event=started';
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
  try {
    final request = await client.getUrl(Uri.parse(url));
    final response = await request.close().timeout(
      const Duration(seconds: 10),
    );
    final body = await response.fold<BytesBuilder>(
      BytesBuilder(),
      (builder, chunk) => builder..add(chunk),
    );
    final decoded = bdecode(body.toBytes());
    if (decoded is Map<String, Object?>) {
      final peers = decoded['peers'];
      if (peers is Uint8List) return _parseCompactPeers(peers);
      if (peers is List) {
        return [
          for (final row in peers)
            if (row is Map<String, Object?>)
              (
                utf8.decode(row['ip'] as Uint8List),
                row['port'] as int,
              ),
        ];
      }
    }
  } finally {
    client.close(force: true);
  }
  return const [];
}

Future<List<(String, int)>> _announceUdp(
  String tracker,
  Uint8List infoHash,
  Uint8List peerId,
  int left,
) async {
  final uri = Uri.parse(tracker);
  final addresses = await InternetAddress.lookup(uri.host);
  if (addresses.isEmpty) return const [];
  final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
  try {
    final random = Random.secure();
    final transactionId = random.nextInt(0xffffffff);
    // connect 请求
    final connect = ByteData(16)
      ..setUint32(0, 0x417)
      ..setUint32(4, 0x27101980)
      ..setUint32(8, 0)
      ..setUint32(12, transactionId);
    socket.send(connect.buffer.asUint8List(), addresses.first, uri.port);
    final completer = Completer<List<(String, int)>>();
    var stage = 0;
    final sub = socket.listen((event) {
      if (event != RawSocketEvent.read) return;
      final datagram = socket.receive();
      if (datagram == null || datagram.data.length < 8) return;
      final data = ByteData.sublistView(datagram.data);
      final action = data.getUint32(0);
      if (data.getUint32(4) != transactionId) return;
      if (action == 0 && stage == 0) {
        stage = 1;
        final connectionId = datagram.data.sublist(8, 16);
        final announce = BytesBuilder()
          ..add(connectionId)
          ..add((ByteData(8)
                ..setUint32(0, 1)
                ..setUint32(4, transactionId))
              .buffer
              .asUint8List())
          ..add(infoHash)
          ..add(peerId)
          ..add((ByteData(40)
                ..setUint64(0, 0)
                ..setUint64(8, left)
                ..setUint64(16, 0)
                ..setUint32(24, 2) // event started
                ..setUint32(28, 0) // ip
                ..setUint32(32, random.nextInt(0xffffffff))
                ..setInt32(36, -1))
              .buffer
              .asUint8List())
          ..add((ByteData(2)..setUint16(0, 6881)).buffer.asUint8List());
        socket.send(announce.toBytes(), addresses.first, uri.port);
      } else if (action == 1) {
        final peers = _parseCompactPeers(
          Uint8List.sublistView(datagram.data, 20),
        );
        if (!completer.isCompleted) completer.complete(peers);
      }
    });
    try {
      return await completer.future.timeout(const Duration(seconds: 10));
    } finally {
      await sub.cancel();
    }
  } finally {
    socket.close();
  }
}

/// 磁力元数据（BEP9 ut_metadata）：连 peer 拿 info 字典。
Future<TorrentMeta> fetchMagnetMeta(MagnetLink magnet) async {
  final peerId = BtSession._peerId;
  final peers = await announcePeers(
    infoHash: magnet.infoHash,
    trackers: [...magnet.trackers, ..._defaultTrackers],
    peerId: peerId,
    left: 0,
  );
  if (peers.isEmpty) {
    throw StateError('磁力找不到 peer（tracker 无响应或无人做种）');
  }
  Object? lastError;
  for (final peer in peers.take(12)) {
    try {
      return await _fetchMetaFromPeer(magnet, peer.$1, peer.$2)
          .timeout(const Duration(seconds: 25));
    } catch (error) {
      lastError = error;
    }
  }
  throw StateError('磁力元数据获取失败：$lastError');
}

Future<TorrentMeta> _fetchMetaFromPeer(
  MagnetLink magnet,
  String host,
  int port,
) async {
  final socket = await Socket.connect(
    host,
    port,
    timeout: const Duration(seconds: 8),
  );
  try {
    final handshake = BytesBuilder()
      ..addByte(19)
      ..add('BitTorrent protocol'.codeUnits)
      ..add([0, 0, 0, 0, 0, 0x10, 0, 0])
      ..add(magnet.infoHash)
      ..add(BtSession._peerId);
    socket.add(handshake.toBytes());
    final ext = bencode({
      'm': {'ut_metadata': 1},
    });
    void sendExt(List<int> payload) {
      final length = payload.length + 1;
      socket.add([
        (length >> 24) & 0xff,
        (length >> 16) & 0xff,
        (length >> 8) & 0xff,
        length & 0xff,
        20,
        ...payload,
      ]);
    }

    sendExt([0, ...ext]);
    var buffer = Uint8List(0);
    var handshaken = false;
    var utId = 0;
    var metadataSize = 0;
    final pieces = <int, Uint8List>{};
    await for (final chunk in socket) {
      buffer = Uint8List.fromList([...buffer, ...chunk]);
      if (!handshaken) {
        if (buffer.length < 68) continue;
        buffer = Uint8List.sublistView(buffer, 68);
        handshaken = true;
      }
      while (buffer.length >= 4) {
        final length = ByteData.sublistView(buffer).getUint32(0);
        if (length == 0) {
          buffer = Uint8List.sublistView(buffer, 4);
          continue;
        }
        if (buffer.length < 4 + length) break;
        final id = buffer[4];
        final payload = Uint8List.sublistView(buffer, 5, 4 + length);
        buffer = Uint8List.sublistView(buffer, 4 + length);
        if (id != 20 || payload.isEmpty) continue;
        final extId = payload[0];
        if (extId == 0) {
          // 扩展握手回包
          final decoded = bdecode(Uint8List.sublistView(payload, 1));
          if (decoded is Map<String, Object?>) {
            final m = decoded['m'];
            if (m is Map<String, Object?>) {
              utId = (m['ut_metadata'] as int?) ?? 0;
            }
            metadataSize = (decoded['metadata_size'] as int?) ?? 0;
          }
          if (utId == 0 || metadataSize == 0) {
            throw StateError('peer 不支持元数据扩展');
          }
          final pieceCount = (metadataSize + 16383) ~/ 16384;
          for (var i = 0; i < pieceCount; i++) {
            sendExt([
              utId,
              ...bencode({'msg_type': 0, 'piece': i}),
            ]);
          }
        } else {
          // ut_metadata 数据：bencode 头 + 原始片
          final reader = _BReader(payload, 1);
          final header = reader.read() as Map<String, Object?>;
          if (header['msg_type'] == 1) {
            final pieceIndex = header['piece'] as int;
            pieces[pieceIndex] = Uint8List.sublistView(payload, reader.pos);
            final pieceCount = (metadataSize + 16383) ~/ 16384;
            if (pieces.length >= pieceCount) {
              final infoBytes = BytesBuilder();
              for (var i = 0; i < pieceCount; i++) {
                infoBytes.add(pieces[i]!);
              }
              final bytes = infoBytes.toBytes();
              final digest = crypto.sha1.convert(bytes).bytes;
              if (!BtSession._bytesEqual(digest, magnet.infoHash)) {
                throw StateError('元数据校验失败');
              }
              final info = bdecode(bytes) as Map<String, Object?>;
              return TorrentMeta.fromInfoDict(
                info,
                magnet.infoHash,
                trackers: magnet.trackers,
              );
            }
          }
        }
      }
    }
    throw StateError('peer 断开');
  } finally {
    socket.destroy();
  }
}

// ---------------------------------------------------------------- FTP
class FtpRangeSource {
  FtpRangeSource(this.uri);

  final Uri uri;
  int? _size;

  Future<Socket> _connect() async {
    final socket = await Socket.connect(
      uri.host,
      uri.port == 0 ? 21 : uri.port,
      timeout: const Duration(seconds: 10),
    );
    return socket;
  }

  /// 一次会话：登录 → PASV → 执行 [action]（数据连接由回调读）。
  Future<T> _session<T>(
    Future<T> Function(
      Future<String> Function(String command) command,
      Future<Socket> Function() openData,
    )
    action,
  ) async {
    final control = await _connect();
    final lines = StreamController<String>.broadcast();
    final lineQueue = <String>[];
    final lineWaiters = <Completer<String>>[];
    lines.stream.listen((line) {
      if (lineWaiters.isNotEmpty) {
        lineWaiters.removeAt(0).complete(line);
      } else {
        lineQueue.add(line);
      }
    });
    var pending = '';
    final sub = control.listen((chunk) {
      pending += utf8.decode(chunk, allowMalformed: true);
      while (pending.contains('\r\n')) {
        final index = pending.indexOf('\r\n');
        lines.add(pending.substring(0, index));
        pending = pending.substring(index + 2);
      }
    });
    Future<String> nextLine() {
      if (lineQueue.isNotEmpty) {
        return Future.value(lineQueue.removeAt(0));
      }
      final completer = Completer<String>();
      lineWaiters.add(completer);
      return completer.future.timeout(const Duration(seconds: 15));
    }

    Future<String> readReply() async {
      var line = await nextLine();
      // 多行回复 xxx-... 直到 xxx 空格
      while (line.length > 3 && line[3] == '-') {
        final code = line.substring(0, 3);
        do {
          line = await nextLine();
        } while (!line.startsWith('$code '));
      }
      return line;
    }

    Future<String> command(String cmd) async {
      control.add(utf8.encode('$cmd\r\n'));
      return readReply();
    }

    try {
      await readReply();
      final user = uri.userInfo.isEmpty
          ? 'anonymous'
          : Uri.decodeComponent(uri.userInfo.split(':').first);
      final pass = uri.userInfo.contains(':')
          ? Uri.decodeComponent(uri.userInfo.split(':').skip(1).join(':'))
          : 'anonymous@';
      var reply = await command('USER $user');
      if (reply.startsWith('331')) reply = await command('PASS $pass');
      if (!reply.startsWith('230')) throw StateError('FTP 登录失败：$reply');
      await command('TYPE I');
      Future<Socket> openData() async {
        final pasv = await command('PASV');
        final match = RegExp(
          r'\((\d+),(\d+),(\d+),(\d+),(\d+),(\d+)\)',
        ).firstMatch(pasv);
        if (match == null) throw StateError('FTP PASV 失败：$pasv');
        final host =
            '${match.group(1)}.${match.group(2)}.${match.group(3)}.${match.group(4)}';
        final port =
            int.parse(match.group(5)!) * 256 + int.parse(match.group(6)!);
        return Socket.connect(host, port, timeout: const Duration(seconds: 10));
      }

      return await action(command, openData);
    } finally {
      await sub.cancel();
      control.destroy();
    }
  }

  Future<int> size() async {
    if (_size != null) return _size!;
    final path = Uri.decodeComponent(uri.path);
    final value = await _session((command, _) async {
      final reply = await command('SIZE $path');
      final match = RegExp(r'213\s+(\d+)').firstMatch(reply);
      if (match == null) throw StateError('FTP 取大小失败：$reply');
      return int.parse(match.group(1)!);
    });
    _size = value;
    return value;
  }

  Future<Uint8List> readRange(int start, int end) async {
    final path = Uri.decodeComponent(uri.path);
    return _session((command, openData) async {
      if (start > 0) {
        final reply = await command('REST $start');
        if (!reply.startsWith('350')) {
          throw StateError('FTP 不支持断点续传：$reply');
        }
      }
      final data = await openData();
      final replyFuture = command('RETR $path');
      final builder = BytesBuilder();
      var remaining = end - start + 1;
      await for (final chunk in data) {
        if (remaining <= 0) break;
        final take = min(remaining, chunk.length);
        builder.add(chunk.sublist(0, take));
        remaining -= take;
        if (remaining <= 0) break;
      }
      data.destroy();
      await replyFuture.catchError((_) => '');
      return builder.toBytes();
    });
  }
}

// ---------------------------------------------------------------- 统一入口
class ThunderEngine {
  ThunderEngine._();

  static final _sessions = <String, Future<String>>{};

  /// 磁力/种子/ED2K/FTP/thunder/ISO → 本地 Range 代理 URL，
  /// 直接喂播放器。同一链接复用同一会话。
  static Future<String> playUrl(String url) {
    final decoded = decodeThunderUrl(url) ?? url;
    return _sessions.putIfAbsent(decoded, () => _start(decoded));
  }

  static Future<String> _start(String url) async {
    final lower = url.toLowerCase();
    if (lower.endsWith('.iso')) {
      final path = url.startsWith('file://')
          ? Uri.parse(url).toFilePath()
          : url;
      // 蓝光 ISO 主片代理（bluray_iso 同口径，这里内联避免循环引用
      // 由调用方 drama_site_play 直接走 BlurayIso；到这里说明是
      // 本地路径形态，同样处理）。
      throw StateError('ISO 请走蓝光主片入口：$path');
    }
    if (lower.startsWith('ftp://')) {
      final source = FtpRangeSource(Uri.parse(url));
      final size = await source.size();
      return _serve(
        size: size,
        name: Uri.parse(url).pathSegments.last,
        read: source.readRange,
      );
    }
    if (lower.startsWith('ed2k://')) {
      final link = parseEd2k(url);
      if (link == null) throw StateError('ED2K 链接解析失败');
      final session = await Ed2kSession.start(link);
      return _serve(
        size: link.size,
        name: link.name,
        read: session.readRange,
      );
    }
    TorrentMeta meta;
    final magnet = parseMagnet(url);
    if (magnet != null) {
      meta = await fetchMagnetMeta(magnet);
    } else if (lower.endsWith('.torrent')) {
      final bytes = url.startsWith('http')
          ? await _downloadBytes(url)
          : await File(
              url.startsWith('file://') ? Uri.parse(url).toFilePath() : url,
            ).readAsBytes();
      meta = TorrentMeta.parseTorrentBytes(bytes);
    } else {
      throw StateError('不支持的 Thunder 链接：$url');
    }
    final hashHex = meta.infoHash
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    final cacheFile = File(
      '${Directory.systemTemp.path}/thunder_cache/$hashHex.bin',
    );
    final session = BtSession(meta, cacheFile);
    await session.start();
    return _serve(
      size: meta.mainFile.length,
      name: meta.mainFile.path.split('/').last,
      read: session.readRange,
    );
  }

  static Future<Uint8List> _downloadBytes(String url) async {
    final client = HttpClient();
    try {
      final request = await client.getUrl(Uri.parse(url));
      final response = await request.close();
      final builder = BytesBuilder();
      await for (final chunk in response) {
        builder.add(chunk);
      }
      return builder.toBytes();
    } finally {
      client.close(force: true);
    }
  }

  static Future<String> _serve({
    required int size,
    required String name,
    required Future<Uint8List> Function(int start, int end) read,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final response = request.response;
      try {
        var start = 0;
        var end = size - 1;
        final range = request.headers.value(HttpHeaders.rangeHeader);
        if (range != null) {
          final match = RegExp(r'bytes=(\d*)-(\d*)').firstMatch(range);
          if (match != null) {
            if (match.group(1)!.isNotEmpty) {
              start = int.parse(match.group(1)!);
            }
            if (match.group(2)!.isNotEmpty) {
              end = int.parse(match.group(2)!);
            }
          }
        }
        if (start < 0) start = 0;
        if (end >= size) end = size - 1;
        // 单次回包上限 8MB，播放器会继续 Range 拉。
        if (end - start + 1 > 8 * 1024 * 1024) {
          end = start + 8 * 1024 * 1024 - 1;
        }
        response.statusCode = range == null
            ? HttpStatus.ok
            : HttpStatus.partialContent;
        response.bufferOutput = false;
        response.headers
          ..set(HttpHeaders.acceptRangesHeader, 'bytes')
          ..set(HttpHeaders.contentLengthHeader, end - start + 1);
        if (range != null) {
          response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $start-$end/$size',
          );
        }
        if (request.method != 'HEAD') {
          response.add(await read(start, end));
        }
        await response.close();
      } catch (error) {
        try {
          response.statusCode = HttpStatus.serviceUnavailable;
          response.write('Thunder 取流失败：$error');
          await response.close();
        } catch (_) {}
      }
    });
    return 'http://127.0.0.1:${server.port}/${Uri.encodeComponent(name)}';
  }
}

// ---------------------------------------------------------------- ED2K
/// ED2K 下载会话（eDonkey 协议子集）：服务器登录取源 → peer
/// 握手 → 分块请求（OP_REQUESTPARTS）→ 落缓存文件边下边播。
/// 协议为公开规范自研实现；真网未验（无可用服务器样本），
/// 失败如实抛错不假装能播。
class Ed2kSession {
  Ed2kSession(this.link, this.cacheFile);

  final Ed2kLink link;
  final File cacheFile;
  final _haveChunks = <int>{};
  final _waiters = <int, List<Completer<void>>>{};
  static const chunkSize = 9728000; // ED2K 分块 9.28MB

  int get chunkCount => (link.size + chunkSize - 1) ~/ chunkSize;

  static const _servers = [
    ('45.82.80.155', 5687),
    ('176.123.5.89', 4725),
    ('85.239.33.123', 4232),
  ];

  static Future<Ed2kSession> start(Ed2kLink link) async {
    final cacheFile = File(
      '${Directory.systemTemp.path}/thunder_cache/ed2k_${link.hashHex}.bin',
    );
    await cacheFile.parent.create(recursive: true);
    if (!await cacheFile.exists()) {
      final raf = await cacheFile.open(mode: FileMode.write);
      await raf.truncate(link.size);
      await raf.close();
    }
    final session = Ed2kSession(link, cacheFile);
    unawaited(session._run());
    return session;
  }

  Future<void> _run() async {
    final sources = <(String, int)>[
      for (final source in link.sources)
        if (source.split(':').length == 2)
          (source.split(':').first, int.parse(source.split(':').last)),
    ];
    if (sources.isEmpty) {
      for (final server in _servers) {
        try {
          sources.addAll(await _getSources(server.$1, server.$2));
          if (sources.isNotEmpty) break;
        } catch (_) {}
      }
    }
    for (final source in sources.take(20)) {
      unawaited(_downloadFromPeer(source.$1, source.$2));
    }
  }

  Uint8List get _hashBytes => Uint8List.fromList([
    for (var i = 0; i < 32; i += 2)
      int.parse(link.hashHex.substring(i, i + 2), radix: 16),
  ]);

  /// 服务器登录 + OP_GETSOURCES，解析 OP_FOUNDSOURCES。
  Future<List<(String, int)>> _getSources(String host, int port) async {
    final socket = await Socket.connect(
      host,
      port,
      timeout: const Duration(seconds: 8),
    );
    try {
      void sendPacket(int opcode, List<int> payload) {
        final length = payload.length + 1;
        socket.add([
          0xe3,
          length & 0xff,
          (length >> 8) & 0xff,
          (length >> 16) & 0xff,
          (length >> 24) & 0xff,
          opcode,
          ...payload,
        ]);
      }

      // OP_LOGINREQUEST: userhash(16) clientid(4) port(2) tagcount(4)
      final login = BytesBuilder()
        ..add(List.filled(16, 0x5a))
        ..add([0, 0, 0, 0])
        ..add([0x2d, 0x18]) // 4661
        ..add([0, 0, 0, 0]);
      sendPacket(0x01, login.toBytes());
      var buffer = Uint8List(0);
      var loggedIn = false;
      await for (final chunk in socket.timeout(
        const Duration(seconds: 15),
      )) {
        buffer = Uint8List.fromList([...buffer, ...chunk]);
        while (buffer.length >= 6) {
          if (buffer[0] != 0xe3) throw StateError('ED2K 服务器协议错误');
          final length = ByteData.sublistView(buffer).getUint32(1, Endian.little);
          if (buffer.length < 5 + length) break;
          final opcode = buffer[5];
          final payload = Uint8List.sublistView(buffer, 6, 5 + length);
          buffer = Uint8List.sublistView(buffer, 5 + length);
          if (opcode == 0x40 && !loggedIn) {
            // OP_IDCHANGE 登录成功 → 请求源
            loggedIn = true;
            sendPacket(0x19, _hashBytes);
          } else if (opcode == 0x42) {
            // OP_FOUNDSOURCES: hash(16) count(1) [ip(4) port(2)]*
            final sources = <(String, int)>[];
            if (payload.length >= 17) {
              final count = payload[16];
              for (var i = 0; i < count; i++) {
                final offset = 17 + i * 6;
                if (offset + 6 > payload.length) break;
                final ip =
                    '${payload[offset]}.${payload[offset + 1]}.${payload[offset + 2]}.${payload[offset + 3]}';
                final peerPort =
                    payload[offset + 4] | (payload[offset + 5] << 8);
                if (peerPort > 0) sources.add((ip, peerPort));
              }
            }
            return sources;
          }
        }
      }
      return const [];
    } finally {
      socket.destroy();
    }
  }

  Future<void> _downloadFromPeer(String host, int port) async {
    Socket socket;
    try {
      socket = await Socket.connect(
        host,
        port,
        timeout: const Duration(seconds: 8),
      );
    } catch (_) {
      return;
    }
    void sendPacket(int opcode, List<int> payload) {
      final length = payload.length + 1;
      socket.add([
        0xe3,
        length & 0xff,
        (length >> 8) & 0xff,
        (length >> 16) & 0xff,
        (length >> 24) & 0xff,
        opcode,
        ...payload,
      ]);
    }

    try {
      // OP_HELLO: hashsize(1)=16 userhash clientid port tagcount
      final hello = BytesBuilder()
        ..addByte(16)
        ..add(List.filled(16, 0x5a))
        ..add([0, 0, 0, 0])
        ..add([0x2d, 0x18])
        ..add([0, 0, 0, 0]);
      sendPacket(0x01, hello.toBytes());
      var buffer = Uint8List(0);
      var requested = false;
      await for (final chunk in socket) {
        buffer = Uint8List.fromList([...buffer, ...chunk]);
        while (buffer.length >= 6) {
          final length = ByteData.sublistView(buffer).getUint32(1, Endian.little);
          if (buffer.length < 5 + length) break;
          final opcode = buffer[5];
          final payload = Uint8List.sublistView(buffer, 6, 5 + length);
          buffer = Uint8List.sublistView(buffer, 5 + length);
          if (opcode == 0x4c && !requested) {
            // OP_HELLOANSWER → 声明要的文件
            requested = true;
            sendPacket(0x4f, _hashBytes); // OP_SETREQFILEID
            sendPacket(0x54, _hashBytes); // OP_STARTUPLOADREQ
          } else if (opcode == 0x46) {
            // OP_SENDINGPART: hash(16) start(4) end(4) data
            if (payload.length < 24) continue;
            final data = ByteData.sublistView(payload);
            final start = data.getUint32(16, Endian.little);
            final body = Uint8List.sublistView(payload, 24);
            final raf = await cacheFile.open(mode: FileMode.append);
            await raf.setPosition(start);
            await raf.writeFrom(body);
            await raf.close();
            final chunkIndex = start ~/ chunkSize;
            _markChunkProgress(chunkIndex, start, body.length);
            _requestNext(sendPacket);
          } else if (opcode == 0x55) {
            // OP_ACCEPTUPLOADREQ → 开始请求分块
            _requestNext(sendPacket);
          }
        }
      }
    } catch (_) {
      socket.destroy();
    }
  }

  final _chunkBytes = <int, int>{};

  void _markChunkProgress(int chunkIndex, int start, int length) {
    _chunkBytes[chunkIndex] = (_chunkBytes[chunkIndex] ?? 0) + length;
    final chunkLength = min(
      chunkSize,
      link.size - chunkIndex * chunkSize,
    );
    if ((_chunkBytes[chunkIndex] ?? 0) >= chunkLength) {
      _haveChunks.add(chunkIndex);
      final waiters = _waiters.remove(chunkIndex) ?? const [];
      for (final waiter in waiters) {
        if (!waiter.isCompleted) waiter.complete();
      }
    }
  }

  int _nextChunk = 0;

  void _requestNext(void Function(int, List<int>) sendPacket) {
    while (_nextChunk < chunkCount && _haveChunks.contains(_nextChunk)) {
      _nextChunk++;
    }
    if (_nextChunk >= chunkCount) return;
    final start = _nextChunk * chunkSize;
    final end = min(link.size, start + chunkSize);
    // OP_REQUESTPARTS: hash(16) start1..3(4*3) end1..3(4*3)
    final payload = BytesBuilder()..add(_hashBytes);
    for (var i = 0; i < 3; i++) {
      final value = i == 0 ? start : 0;
      payload.add(
        (ByteData(4)..setUint32(0, value, Endian.little)).buffer.asUint8List(),
      );
    }
    for (var i = 0; i < 3; i++) {
      final value = i == 0 ? end : 0;
      payload.add(
        (ByteData(4)..setUint32(0, value, Endian.little)).buffer.asUint8List(),
      );
    }
    sendPacket(0x47, payload.toBytes());
  }

  Future<Uint8List> readRange(int start, int end) async {
    final firstChunk = start ~/ chunkSize;
    final lastChunk = end ~/ chunkSize;
    for (var chunk = firstChunk; chunk <= lastChunk; chunk++) {
      if (_haveChunks.contains(chunk)) continue;
      final completer = Completer<void>();
      _waiters.putIfAbsent(chunk, () => []).add(completer);
      await completer.future.timeout(const Duration(seconds: 90));
    }
    final raf = await cacheFile.open();
    try {
      await raf.setPosition(start);
      return await raf.read(end - start + 1);
    } finally {
      await raf.close();
    }
  }
}
