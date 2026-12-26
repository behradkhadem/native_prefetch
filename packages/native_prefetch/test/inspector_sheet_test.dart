import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:native_prefetch/native_prefetch.dart';
import 'package:native_prefetch/native_prefetch_platform_interface.dart';

class _FakeInspectorPlatform extends NativePrefetchPlatform {
  _FakeInspectorPlatform({
    required this.cacheDirPath,
    required this.configDirPath,
  });

  final String cacheDirPath;
  final String configDirPath;
  bool clearAllCalled = false;
  String? lastTriggeredEndpoint;

  @override
  Future<AttachResult> attach(AttachRequest request) async {
    return AttachResult(
      cacheDirPath: cacheDirPath,
      configDirPath: configDirPath,
    );
  }

  @override
  Future<PrefetchStatsMessage> getStats() async {
    return PrefetchStatsMessage(
      entryCount: 1,
      totalCacheBytes: 2048,
      backoffHostCount: 1,
      lastPrefetchTimestampMs: DateTime.now().millisecondsSinceEpoch,
    );
  }

  @override
  Future<List<PrefetchLogEntryMessage>> getRecentLogs(int limit) async {
    return <PrefetchLogEntryMessage>[
      PrefetchLogEntryMessage(
        timestampMs: DateTime.now().millisecondsSinceEpoch,
        endpointId: 'chat_thread',
        urlTemplateRedacted: 'https://api.example.com/v1/threads/{threadId}',
        statusCode: 200,
        latencyMs: 42,
        bodyBytes: 512,
        source: 'ios_nse',
        outcome: 'ok_200',
      ),
    ];
  }

  @override
  Future<void> clearAll() async {
    clearAllCalled = true;
  }

  @override
  Future<PrefetchTriggerResultMessage> triggerManualPrefetch(
    String endpointId,
    Map<String, String> params,
  ) async {
    lastTriggeredEndpoint = endpointId;
    return PrefetchTriggerResultMessage(
      endpointId: endpointId,
      outcome: 'ok_200',
      statusCode: 200,
      latencyMs: 30,
      bodyBytes: 128,
    );
  }
}

void main() {
  late Directory tempDir;
  late _FakeInspectorPlatform platform;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('npf_inspector_test_');
    NativePrefetch.resetForTesting();
    platform = _FakeInspectorPlatform(
      cacheDirPath: '${tempDir.path}/cache',
      configDirPath: '${tempDir.path}/config',
    );
    NativePrefetchPlatform.instance = platform;
    await NativePrefetch.attach(encryptBodiesAtRest: false);

    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    await NativePrefetch.store!.writeEntryAtomicForTesting(
      cacheKey: 'abc123',
      metadata: NpfMetadata(
        endpointId: 'chat_thread',
        userScope: 'anonymous',
        method: 'GET',
        normalizedUrl: 'https://api.example.com/v1/threads/42',
        statusCode: 200,
        headers: const <String, List<String>>{},
        fetchedAtMs: nowMs - 1000,
        expiresAtMs: nowMs + 60000,
        source: 'ios_nse',
      ),
      bodyBytes: Uint8List.fromList(utf8.encode('{"ok":true}')),
    );

    final File backoffFile = File('${tempDir.path}/config/backoff.json');
    await backoffFile.parent.create(recursive: true);
    await backoffFile.writeAsString(
      jsonEncode(<String, Object?>{
        'schemaVersion': 1,
        'hosts': <String, Object?>{
          'api.example.com': <String, Object?>{
            'backoffUntilMs': nowMs + 30000,
            'reasonStatus': 429,
          },
        },
      }),
    );
  });

  tearDown(() async {
    NativePrefetch.resetForTesting();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  testWidgets('renders cache entries, logs, backoff hosts, and manual trigger', (
    WidgetTester tester,
  ) async {
    await tester.runAsync(() async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(body: NativePrefetchInspectorSheet()),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();

    expect(find.text('Native Prefetch Inspector'), findsOneWidget);
    expect(find.text('Entries: 1'), findsOneWidget);
    expect(find.text('chat_thread (200)'), findsOneWidget);

    // Switch to Logs tab
    await tester.tap(find.text('Logs'));
    await tester.pumpAndSettle();
    expect(find.text('chat_thread • ok_200'), findsOneWidget);

    // Switch to Backoff tab and trigger manual prefetch
    await tester.tap(find.text('Backoff'));
    await tester.pumpAndSettle();
    expect(find.text('api.example.com'), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'inbox_summary');
    await tester.runAsync(() async {
      await tester.tap(find.text('Trigger'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();

    expect(platform.lastTriggeredEndpoint, 'inbox_summary');
    expect(find.textContaining('inbox_summary: ok_200'), findsOneWidget);

    // Clear All button
    await tester.runAsync(() async {
      await tester.tap(find.text('Clear All'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();
    expect(platform.clearAllCalled, isTrue);
  });
}
