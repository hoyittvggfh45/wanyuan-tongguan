import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/backend_transport.dart';

void main() {
  test('running patch bundle core resolves to native path', () async {
    final path = await RustBackendTransport.hotPatchCorePath(
      statusLoader: () async => {
        'runningPatch': 43,
        'bundleDir': '/data/files/hotpatch/bundle-43',
      },
      fileExists: (p) => p.endsWith('native/libfqapi_core.so'),
    );
    expect(path, '/data/files/hotpatch/bundle-43/native/libfqapi_core.so');
  });

  test('no running patch or missing file falls back to bundled core',
      () async {
    expect(
      await RustBackendTransport.hotPatchCorePath(
        statusLoader: () async => {'runningPatch': 0, 'bundleDir': '/x'},
        fileExists: (_) => true,
      ),
      isNull,
    );
    expect(
      await RustBackendTransport.hotPatchCorePath(
        statusLoader: () async => {'runningPatch': 43, 'bundleDir': '/x'},
        fileExists: (_) => false,
      ),
      isNull,
    );
  });
}
