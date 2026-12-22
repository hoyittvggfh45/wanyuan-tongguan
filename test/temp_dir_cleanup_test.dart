import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'support/temp_dir.dart';

void main() {
  test('deleteTempDir retries transient not-empty errors', () async {
    final dir = await Directory.systemTemp.createTemp('s30_temp_');
    var calls = 0;
    await deleteTempDir(
      dir,
      baseDelay: Duration.zero,
      delete: (d) async {
        calls++;
        if (calls < 3) {
          throw FileSystemException(
            'delete failed',
            d.path,
            const OSError('Directory not empty', 39),
          );
        }
        await d.delete(recursive: true);
      },
    );
    expect(calls, 3);
    expect(await dir.exists(), isFalse);
  });

  test('isRetryableTempDirDeleteError classifies platform codes', () {
    expect(
      isRetryableTempDirDeleteError(
        const FileSystemException('x', null, OSError('busy', 32)),
        isWindows: true,
        isMacOS: false,
        isLinux: false,
      ),
      isTrue,
    );
    expect(
      isRetryableTempDirDeleteError(
        const FileSystemException('x', null, OSError('denied', 13)),
        isWindows: false,
        isMacOS: false,
        isLinux: true,
      ),
      isFalse,
    );
  });
}
