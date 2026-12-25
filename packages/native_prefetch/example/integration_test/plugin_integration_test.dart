import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:native_prefetch/native_prefetch.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('canonicalizer produces deterministic 64-char SHA-256 key', (
    WidgetTester tester,
  ) async {
    final CanonicalizedRequest result = RequestCanonicalizer.canonicalize(
      method: 'GET',
      url: 'https://api.example.com/v1/feed?b=2&a=1',
    );
    expect(result.cacheKey.length, 64);
    expect(result.normalizedUrl, 'https://api.example.com/v1/feed?a=1&b=2');
  });
}
