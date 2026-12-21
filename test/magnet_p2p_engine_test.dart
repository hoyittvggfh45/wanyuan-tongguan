import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/cloud_drive/magnet_p2p_engine.dart';

void main() {
  group('磁力边下边播引擎客户端', () {
    test('种子文件挑正片：最大视频优先，非视频不抢', () {
      final files = [
        const MagnetP2pFile(index: 0, name: 'readme.txt', size: 999999999),
        const MagnetP2pFile(index: 1, name: 'sample.mp4', size: 1000),
        const MagnetP2pFile(index: 2, name: 'ABC-123.mkv', size: 5000000),
        const MagnetP2pFile(index: 3, name: 'cover.jpg', size: 2000),
      ];
      expect(pickMagnetP2pVideoFile(files)?.index, 2);
      expect(
        pickMagnetP2pVideoFile(const [
          MagnetP2pFile(index: 0, name: 'a.bin', size: 10),
          MagnetP2pFile(index: 1, name: 'b.bin', size: 20),
        ])?.index,
        1,
      );
      expect(pickMagnetP2pVideoFile(const []), isNull);
    });

    test('状态行文案：进度速率节点实报', () {
      expect(
        magnetP2pStatusText(
          const MagnetP2pStats(
            progress: 0.01,
            downRate: 457 * 1024,
            peers: 6,
            completed: 100,
            size: 10000,
          ),
        ),
        '磁力 1% · 457 KB/s · 6 节点',
      );
      expect(
        magnetP2pStatusText(
          const MagnetP2pStats(
            progress: 0.5,
            downRate: 2 * 1024 * 1024,
            peers: 20,
            completed: 5,
            size: 10,
          ),
        ),
        '磁力 50% · 2.0 MB/s · 20 节点',
      );
    });

    test('引擎回包解析：ok 带文件表，error 带原因，坏包不抛', () {
      final ok = parseMagnetEngineReply(
        '{"state":"ok","handle":3,"url":"http://127.0.0.1:9/stream/x",'
        '"files":[{"index":0,"name":"a.mp4","size":123}]}',
      );
      expect(ok.ok, isTrue);
      expect(magnetP2pFilesOf(ok.json).single.name, 'a.mp4');
      final err = parseMagnetEngineReply(
        '{"state":"timeout","error":"metadata timeout"}',
      );
      expect(err.ok, isFalse);
      expect(err.error, 'metadata timeout');
      expect(parseMagnetEngineReply('not json').ok, isFalse);
    });
  });
}
