// 大库导入提速+增量包（2027-01-02）：
// 1. writeStreamBackpressured 逐块落盘、取消删半截、追加不删。
// 2. 增量包标记嗅探（明文/gzip/非增量）。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/actress_incremental_import.dart';
import 'package:fqapp/services/stream_copy.dart';
import 'package:path/path.dart' as path;

void main() {
  late Directory tmpDir;
  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('incremental_test');
    addTearDown(() {
      if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
    });
  });

  test('背压写盘内容一致、进度末次等于总量', () async {
    final dest = File(path.join(tmpDir.path, 'a.db'));
    final progress = <int>[];
    final written = await writeStreamBackpressured(
      Stream.fromIterable([
        List<int>.filled(100000, 1),
        List<int>.filled(50000, 2),
      ]),
      dest,
      onProgressBytes: progress.add,
    );
    expect(written, 150000);
    expect(await dest.length(), 150000);
    expect(progress.last, 150000);
  });

  test('背压写盘取消删半截；追加模式保留存量', () async {
    final dest = File(path.join(tmpDir.path, 'b.db'));
    await expectLater(
      writeStreamBackpressured(
        Stream.fromIterable([List<int>.filled(10, 1)]),
        dest,
        isCancelled: () => true,
      ),
      throwsA(isA<StreamCopyCancelled>()),
    );
    expect(dest.existsSync(), isFalse);

    await dest.writeAsBytes(List<int>.filled(5, 9));
    final written = await writeStreamBackpressured(
      Stream.fromIterable([List<int>.filled(7, 3)]),
      dest,
      append: true,
    );
    expect(written, 7);
    expect(await dest.length(), 12);
  });

  test('增量标记嗅探：明文/gzip 认版号，整包 sql 不认', () async {
    final plain = File(path.join(tmpDir.path, 'delta.sql'));
    await plain.writeAsString(
      '-- hongmeng-incremental v1 base=v8 target=v9\n'
      "INSERT OR IGNORE INTO videos(vod_id) VALUES('x');\n",
    );
    final header = await sniffIncrementalSql(plain.path);
    expect(header?.base, 'v8');
    expect(header?.target, 'v9');

    final gz = File(path.join(tmpDir.path, 'delta.sql.gz'));
    await gz.writeAsBytes(
      gzip.encode(
        '-- hongmeng-incremental v1 base=v9 target=v10\n'.codeUnits,
      ),
    );
    expect((await sniffIncrementalSql(gz.path))?.target, 'v10');

    final full = File(path.join(tmpDir.path, 'full.sql'));
    await full.writeAsString('CREATE TABLE videos(vod_id TEXT);\n');
    expect(await sniffIncrementalSql(full.path), isNull);
  });
}
