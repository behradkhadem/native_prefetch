import 'package:flutter_test/flutter_test.dart';
import 'package:native_prefetch_example/main.dart';

void main() {
  testWidgets('Renders NativePrefetchExampleApp', (WidgetTester tester) async {
    await tester.pumpWidget(const NativePrefetchExampleApp());
    expect(find.text('native_prefetch v1.0.0 Example'), findsOneWidget);
  });
}
