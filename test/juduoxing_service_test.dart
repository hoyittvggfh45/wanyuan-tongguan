import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/juduoxing_service.dart';

void main() {
  test('exec 落点由 bundle assets 目录上溯推导', () {
    expect(
      JuduoxingService.execPathFromAssetsDir('/data/files/hotpatch/bundle-42/assets'),
      '/data/files/hotpatch/bundle-42/exec/juduoxing',
    );
    expect(JuduoxingService.execPathFromAssetsDir(null), isNull);
    expect(JuduoxingService.execPathFromAssetsDir(''), isNull);
  });
}
