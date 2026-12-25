import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:native_prefetch/native_prefetch.dart';
import 'package:native_prefetch/src/platform/platform.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class _FakeNativePrefetchPlatform extends NativePrefetchPlatform
    with MockPlatformInterfaceMixin {
  _FakeNativePrefetchPlatform({
    required this.cacheDirPath,
    required this.configDirPath,
    this.dekBytes,
  });

  final String cacheDirPath;
  final String configDirPath;
  final Uint8List? dekBytes;

  int attachCalls = 0;
  int configureCalls = 0;
  int clearAllCalls = 0;
  String? lastUserScope;
  Map<String, String>? lastDefaultHeaders;
  Map<String, String>? lastStaticAuthHeaders;
  ManagedAuthRequest? lastManagedAuth;
  int tokenGeneration = 1;
  String accessToken = 'tok_v1';

  @override
  Future<AttachResult> attach(AttachRequest request) async {
    attachCalls += 1;
    return AttachResult(
      cacheDirPath: cacheDirPath,
      configDirPath: configDirPath,
      unwrappedDekBytes: request.encryptBodiesAtRest ? dekBytes : null,
    );
  }

  @override
  Future<void> configure(ConfigureRequest request) async {
    configureCalls += 1;
    final File file = File('$configDirPath${Platform.pathSeparator}manifest.json');
    await file.parent.create(recursive: true);
    await file.writeAsString(request.manifestJson, flush: true);
  }

  @override
  Future<void> setDefaultHeaders(Map<String, String> headers) async {
    lastDefaultHeaders = headers;
  }

  @override
  Future<void> setUserScope(String? userScope) async {
    lastUserScope = userScope;
  }

  @override
  Future<void> setStaticAuthHeaders(Map<String, String> headers) async {
    lastStaticAuthHeaders = headers;
  }

  @override
  Future<void> setManagedAuth(ManagedAuthRequest request) async {
    lastManagedAuth = request;
    tokenGeneration += 1;
    accessToken = request.accessToken;
  }

  @override
  Future<AuthSnapshotMessage> getAuthSnapshot() async {
    return AuthSnapshotMessage(
      accessToken: accessToken,
      tokenGeneration: tokenGeneration,
    );
  }

  @override
  Future<AuthSnapshotMessage> refreshAccessToken(int expectedGeneration) async {
    if (expectedGeneration >= tokenGeneration) {
      tokenGeneration += 1;
      accessToken = 'tok_v$tokenGeneration';
    }
    return AuthSnapshotMessage(
      accessToken: accessToken,
      tokenGeneration: tokenGeneration,
    );
  }

  @override
  Future<void> writeEntry(WriteEntryRequest request) async {}

  @override
  Future<void> clearAll() async {
    clearAllCalls += 1;
  }

  @override
  Future<PrefetchStatsMessage> getStats() async {
    return PrefetchStatsMessage(
      entryCount: 3,
      totalCacheBytes: 4096,
      backoffHostCount: 1,
      lastPrefetchTimestampMs: 1797838200000,
    );
  }

  @override
  Future<List<PrefetchLogEntryMessage>> getRecentLogs(int limit) async {
    return <PrefetchLogEntryMessage>[
      PrefetchLogEntryMessage(
        timestampMs: 1797838200000,
        endpointId: 'home_feed',
        urlTemplateRedacted: 'https://api.example.com/v1/feed',
        statusCode: 200,
        latencyMs: 142,
        bodyBytes: 1024,
        source: 'android_push',
        outcome: 'ok_200',
      ),
    ];
  }

  @override
  Future<PrefetchTriggerResultMessage> triggerManualPrefetch(
    String endpointId,
    Map<String, String> params,
  ) async {
    return PrefetchTriggerResultMessage(
      endpointId: endpointId,
      outcome: 'ok_200',
      statusCode: 200,
      latencyMs: 88,
      bodyBytes: 512,
    );
  }
}

void main() {
  late Directory rootDir;
  late Directory cacheDir;
  late Directory configDir;
  late _FakeNativePrefetchPlatform fakePlatform;
  final Uint8List testDek = Uint8List.fromList(
    List<int>.generate(32, (int i) => (i + 17) & 0xFF),
  );

  setUp(() {
    NativePrefetch.resetForTesting();
    rootDir = Directory.systemTemp.createTempSync('native_prefetch_test_');
    cacheDir = Directory('${rootDir.path}${Platform.pathSeparator}cache')
      ..createSync();
    configDir = Directory('${rootDir.path}${Platform.pathSeparator}config')
      ..createSync();
    fakePlatform = _FakeNativePrefetchPlatform(
      cacheDirPath: cacheDir.path,
      configDirPath: configDir.path,
      dekBytes: testDek,
    );
    NativePrefetchPlatform.instance = fakePlatform;
  });

  tearDown(() {
    NativePrefetch.resetForTesting();
    if (rootDir.existsSync()) {
      rootDir.deleteSync(recursive: true);
    }
  });

  test('default platform instance is PigeonNativePrefetchPlatform', () {
    NativePrefetchPlatform.instance = PigeonNativePrefetchPlatform();
    expect(
      NativePrefetchPlatform.instance,
      isInstanceOf<PigeonNativePrefetchPlatform>(),
    );
  });

  test('attach() + configure() skips native IPC when manifestSha256 is unchanged', () async {
    await NativePrefetch.attach(
      iosAppGroupId: 'group.com.example.app',
      encryptBodiesAtRest: true,
    );
    expect(NativePrefetch.isAttached, isTrue);
    expect(fakePlatform.attachCalls, 1);

    final List<PrefetchEndpoint> endpoints = <PrefetchEndpoint>[
      PrefetchEndpoint.scheduled(
        id: 'home_feed',
        url: 'https://api.example.com/v1/feed',
        interval: const Duration(hours: 2),
        ttl: const Duration(hours: 6),
      ),
      PrefetchEndpoint.onPushPost(
        id: 'graphql_inbox',
        urlTemplate: 'https://api.example.com/graphql',
        bodyTemplate: const <String, Object?>{'query': '{ viewer { id } }'},
        ttl: const Duration(minutes: 15),
      ),
    ];

    await NativePrefetch.configure(
      config: const NativePrefetchConfig(maxCacheSizeMb: 50),
      endpoints: endpoints,
    );
    expect(fakePlatform.configureCalls, 1);

    // Second identical configure() MUST be a fast-path no-op.
    await NativePrefetch.configure(
      config: const NativePrefetchConfig(maxCacheSizeMb: 50),
      endpoints: endpoints.reversed.toList(),
    );
    expect(fakePlatform.configureCalls, 1);

    // Changing a config value triggers a new native configure() write.
    await NativePrefetch.configure(
      config: const NativePrefetchConfig(maxCacheSizeMb: 100),
      endpoints: endpoints,
    );
    expect(fakePlatform.configureCalls, 2);
  });

  test('hot-restart lazy DEK recovery re-invokes attach() once on encrypted hit', () async {
    await NativePrefetch.attach(encryptBodiesAtRest: true);
    expect(fakePlatform.attachCalls, 1);

    await NativePrefetch.store!.writeEntryAtomicForTesting(
      cacheKey: 'enc_key',
      metadata: NpfMetadata(
        endpointId: 'chat_thread',
        userScope: 'anonymous',
        method: 'GET',
        normalizedUrl: 'https://api.example.com/chat',
        statusCode: 200,
        headers: const <String, List<String>>{},
        fetchedAtMs: 1000,
        expiresAtMs: 9000,
        source: NativePrefetchSource.iosNse.wireValue,
      ),
      bodyBytes: Uint8List.fromList(utf8.encode('{"msg":"recovered"}')),
      dekBytes: testDek,
    );

    // Simulate Flutter hot restart wiping RAM DEK.
    NativePrefetch.clearDekForTesting();

    final NpfReadResult result = await NativePrefetch.readCachedEntry(
      'enc_key',
      nowMs: 2000,
    );
    expect(fakePlatform.attachCalls, 2);
    expect(result.isHit, isTrue);
    expect(utf8.decode(result.entry!.bodyBytes), '{"msg":"recovered"}');
  });

  test('runtime context, dual-mode auth, stats, logs, and manual trigger delegate cleanly', () async {
    await NativePrefetch.attach();

    await NativePrefetch.setUserScope('user_42');
    expect(
      NativePrefetch.userScope,
      RequestCanonicalizer.hashUserScope('user_42'),
    );
    expect(fakePlatform.lastUserScope, NativePrefetch.userScope);

    await NativePrefetch.setDefaultHeaders(const <String, String>{
      'Accept-Language': 'en-US',
    });
    expect(fakePlatform.lastDefaultHeaders, const <String, String>{
      'Accept-Language': 'en-US',
    });

    await NativePrefetch.setStaticAuthHeaders(const <String, String>{
      'Authorization': 'Bearer static',
    });
    expect(fakePlatform.lastStaticAuthHeaders?['Authorization'], 'Bearer static');

    await NativePrefetch.setManagedAuth(
      const AuthCredentials.bearer(
        accessToken: 'tok_initial',
        refreshConfig: TokenRefreshConfig(
          url: 'https://auth.example.com/token',
          method: 'POST',
          bodyTemplate: <String, Object?>{'grant_type': 'refresh_token'},
          refreshToken: 'ref_123',
          accessTokenJsonPath: r'$.access_token',
        ),
      ),
    );
    final AuthSnapshot snap1 = await NativePrefetch.getAuthSnapshot();
    expect(snap1.accessToken, 'tok_initial');
    expect(snap1.tokenGeneration, 2);

    final AuthSnapshot snap2 = await NativePrefetch.refreshAccessToken(
      expectedGeneration: 2,
    );
    expect(snap2.tokenGeneration, 3);
    expect(snap2.accessToken, 'tok_v3');

    final PrefetchStats stats = await NativePrefetch.getStats();
    expect(stats.entryCount, 3);
    expect(stats.totalCacheBytes, 4096);

    final List<PrefetchLogEntry> logs = await NativePrefetch.getRecentLogs();
    expect(logs, hasLength(1));
    expect(logs.first.outcome, 'ok_200');

    final PrefetchTriggerResult trigger =
        await NativePrefetch.triggerManualPrefetch('home_feed');
    expect(trigger.outcome, 'ok_200');

    await NativePrefetch.clearAll();
    expect(fakePlatform.clearAllCalls, 1);
    expect(NativePrefetch.userScope, 'anonymous');
  });
}
