import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// Edge 朗读手写 WebSocket（2026-12-30 定根）：Dart 内置
/// WebSocket.connect 的握手头形态（头序/大小写/附加头）被
/// 微软服务端指纹识别拒收 403，手机与本机同型，表现为换
/// 男声还是落百度女声。同一出口同一 token，手写握手按现行
/// 客户端头序原样发出即 101（本机真网实测：内置 WS 403、
/// 手写 101 回真人男女音频）。故合成走手写帧，不用内置 WS。
class EdgeWebSocket {
  EdgeWebSocket._(this._socket);

  final SecureSocket _socket;
  final _buffer = BytesBuilder(copy: false);
  final _messages = StreamController<Object>();
  StreamSubscription<List<int>>? _sub;
  bool _closed = false;

  /// 文本帧回 String、二进制帧回 Uint8List。
  Stream<Object> get messages => _messages.stream;

  static String _hex(int n) => List.generate(
    n,
    (_) => '0123456789ABCDEF'[Random.secure().nextInt(16)],
  ).join();

  static Future<EdgeWebSocket> connect(String pathAndQuery) async {
    const host = 'speech.platform.bing.com';
    final socket = await _connectTls(host);
    final ws = EdgeWebSocket._(socket);
    try {
      await ws._handshake(host, pathAndQuery);
    } catch (_) {
      try {
        await socket.close();
      } catch (_) {}
      rethrow;
    }
    return ws;
  }

  static Future<SecureSocket> _connectTls(String host) async {
    // 桌面/开发环境有 https_proxy 时走 CONNECT 隧道；手机直连。
    final proxyText =
        Platform.environment['https_proxy'] ??
        Platform.environment['HTTPS_PROXY'];
    if (proxyText == null || proxyText.isEmpty) {
      return SecureSocket.connect(
        host,
        443,
        timeout: const Duration(seconds: 25),
      );
    }
    final proxy = Uri.parse(proxyText);
    final raw = await Socket.connect(
      proxy.host,
      proxy.port,
      timeout: const Duration(seconds: 25),
    );
    final buffer = <int>[];
    final done = Completer<void>();
    late StreamSubscription<List<int>> sub;
    sub = raw.listen(
      (chunk) {
        buffer.addAll(chunk);
        if (utf8.decode(buffer, allowMalformed: true).contains('\r\n\r\n') &&
            !done.isCompleted) {
          sub.pause();
          done.complete();
        }
      },
      onError: (Object e) {
        if (!done.isCompleted) done.completeError(e);
      },
    );
    final auth = proxy.userInfo.isEmpty
        ? ''
        : 'Proxy-Authorization: Basic ${base64Encode(utf8.encode(proxy.userInfo))}\r\n';
    raw.write(
      'CONNECT $host:443 HTTP/1.1\r\nHost: $host:443\r\n$auth'
      'Proxy-Connection: keep-alive\r\n\r\n',
    );
    await done.future.timeout(const Duration(seconds: 25));
    final status = utf8
        .decode(buffer, allowMalformed: true)
        .split('\r\n')
        .first;
    if (!status.contains(' 200')) {
      await raw.close();
      throw StateError('代理 CONNECT 失败：$status');
    }
    return SecureSocket.secure(raw, host: host);
  }

  Future<void> _handshake(String host, String pathAndQuery) async {
    final key = base64Encode(
      List.generate(16, (_) => Random.secure().nextInt(256)),
    );
    // 单订阅 socket：握手头与后续帧共用一条流解析，握手完成
    // 前的字节先攒头、剩余字节进帧缓冲。
    final headBuffer = <int>[];
    final handshakeDone = Completer<void>();
    var handshakeParsed = false;
    _sub = _socket.listen(
      (chunk) {
        if (!handshakeParsed) {
          headBuffer.addAll(chunk);
          final headEnd = _headerEnd(headBuffer);
          if (headEnd < 0) return;
          handshakeParsed = true;
          _handshakeHead = utf8.decode(
            headBuffer.sublist(0, headEnd),
            allowMalformed: true,
          );
          if (headEnd < headBuffer.length) {
            _buffer.add(headBuffer.sublist(headEnd));
          }
          if (!handshakeDone.isCompleted) handshakeDone.complete();
          _drainFrames();
          return;
        }
        _buffer.add(chunk);
        _drainFrames();
      },
      onError: (Object e) {
        if (!handshakeDone.isCompleted) {
          handshakeDone.completeError(e);
        } else if (!_messages.isClosed) {
          _messages.addError(e);
        }
      },
      onDone: () {
        if (!handshakeDone.isCompleted) {
          handshakeDone.completeError(StateError('Edge 握手连接被关闭'));
        } else if (!_messages.isClosed) {
          _messages.close();
        }
      },
    );
    // 头序与大小写照现行客户端原样：这是过指纹的关键，别改。
    _socket.write(
      'GET $pathAndQuery HTTP/1.1\r\n'
      'Host: $host\r\n'
      'Upgrade: websocket\r\n'
      'Connection: Upgrade\r\n'
      'Sec-WebSocket-Key: $key\r\n'
      'Sec-WebSocket-Version: 13\r\n'
      'Pragma: no-cache\r\n'
      'Cache-Control: no-cache\r\n'
      'Origin: chrome-extension://jdiccldimpdaibmpdkjnbmckianbfold\r\n'
      'User-Agent: Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
      'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/143.0.0.0 '
      'Safari/537.36 Edg/143.0.0.0\r\n'
      'Accept-Encoding: gzip, deflate, br, zstd\r\n'
      'Accept-Language: en-US,en;q=0.9\r\n'
      'Cookie: muid=${_hex(32)};\r\n'
      '\r\n',
    );
    await handshakeDone.future.timeout(const Duration(seconds: 25));
    final statusLine = _handshakeHead.split('\r\n').first;
    if (!statusLine.contains(' 101')) {
      throw StateError('Edge 握手被拒：$statusLine');
    }
  }

  String _handshakeHead = '';

  static int _headerEnd(List<int> buffer) {
    for (var i = 0; i + 3 < buffer.length; i++) {
      if (buffer[i] == 13 &&
          buffer[i + 1] == 10 &&
          buffer[i + 2] == 13 &&
          buffer[i + 3] == 10) {
        return i + 4;
      }
    }
    return -1;
  }

  int _fragmentOpcode = 0;
  final _fragment = BytesBuilder(copy: false);

  void _drainFrames() {
    while (true) {
      final bytes = _buffer.toBytes();
      if (bytes.length < 2) return;
      final fin = bytes[0] & 0x80 != 0;
      final opcode = bytes[0] & 0x0f;
      final masked = bytes[1] & 0x80 != 0;
      var length = bytes[1] & 0x7f;
      var offset = 2;
      if (length == 126) {
        if (bytes.length < offset + 2) return;
        length = (bytes[offset] << 8) | bytes[offset + 1];
        offset += 2;
      } else if (length == 127) {
        if (bytes.length < offset + 8) return;
        length = ByteData.sublistView(
          bytes,
          offset,
          offset + 8,
        ).getUint64(0, Endian.big);
        offset += 8;
      }
      List<int>? mask;
      if (masked) {
        if (bytes.length < offset + 4) return;
        mask = bytes.sublist(offset, offset + 4);
        offset += 4;
      }
      if (bytes.length < offset + length) return;
      var payload = bytes.sublist(offset, offset + length);
      if (mask != null) {
        payload = Uint8List.fromList([
          for (var i = 0; i < payload.length; i++) payload[i] ^ mask[i % 4],
        ]);
      }
      _buffer.clear();
      if (offset + length < bytes.length) {
        _buffer.add(bytes.sublist(offset + length));
      }
      switch (opcode) {
        case 0x9: // ping -> pong
          _sendFrame(0xA, payload);
        case 0x8: // close
          if (!_messages.isClosed) _messages.close();
          return;
        case 0x1:
        case 0x2:
          if (fin) {
            _emit(opcode, payload);
          } else {
            _fragmentOpcode = opcode;
            _fragment.add(payload);
          }
        case 0x0: // continuation
          _fragment.add(payload);
          if (fin) {
            _emit(_fragmentOpcode, _fragment.takeBytes());
          }
      }
    }
  }

  void _emit(int opcode, List<int> payload) {
    if (_messages.isClosed) return;
    if (opcode == 0x1) {
      _messages.add(utf8.decode(payload, allowMalformed: true));
    } else {
      _messages.add(Uint8List.fromList(payload));
    }
  }

  void sendText(String text) => _sendFrame(0x1, utf8.encode(text));

  void _sendFrame(int opcode, List<int> payload) {
    if (_closed) return;
    final mask = List.generate(4, (_) => Random.secure().nextInt(256));
    final header = BytesBuilder();
    header.addByte(0x80 | opcode);
    if (payload.length < 126) {
      header.addByte(0x80 | payload.length);
    } else if (payload.length < 65536) {
      header.addByte(0x80 | 126);
      header.addByte(payload.length >> 8);
      header.addByte(payload.length & 0xff);
    } else {
      header.addByte(0x80 | 127);
      final lengthBytes = ByteData(8)..setUint64(0, payload.length, Endian.big);
      header.add(lengthBytes.buffer.asUint8List());
    }
    header.add(mask);
    header.add([
      for (var i = 0; i < payload.length; i++) payload[i] ^ mask[i % 4],
    ]);
    _socket.add(header.takeBytes());
  }

  Future<void> close() async {
    _closed = true;
    try {
      _sendFrame(0x8, const []);
    } catch (_) {}
    await _sub?.cancel();
    try {
      await _socket.close();
    } catch (_) {}
    if (!_messages.isClosed) await _messages.close();
  }
}
