import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/services/display_refresh_rate.dart';

void main() {
  test('budgetForRefreshRate follows panel rate, falls back to 60Hz', () {
    expect(DisplayRefreshRate.budgetForRefreshRate(120), closeTo(8.333, 0.001));
    expect(DisplayRefreshRate.budgetForRefreshRate(60), closeTo(16.667, 0.001));
    expect(DisplayRefreshRate.budgetForRefreshRate(0), closeTo(16.667, 0.001));
    expect(
      DisplayRefreshRate.budgetForRefreshRate(double.nan),
      closeTo(16.667, 0.001),
    );
    expect(DisplayRefreshRate.budgetForRefreshRate(10), closeTo(16.667, 0.001));
  });
}
