import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:native_prefetch/native_prefetch.dart';
import 'package:native_prefetch/native_prefetch_platform_interface.dart';
import 'package:native_prefetch_http/native_prefetch_http.dart';

class _FakePlatform extends NativePrefetchPlatform {
  _FakePlatform({
    required this.cacheDirPath,
    required this.configDirPath,
  });

  final String cacheDirPath;
  final String configDirPath;

  @override
  Future<AttachResult> attach(AttachRequest request) async {
    return AttachResult(
      cacheDirPath: cacheDirPath,
      configDirPath: configDirPath,
    );
  }
}

class _UnmodifiableHeaderRequest extends http.BaseRequest {
  _UnmodifiableHeaderRequest(super.method, super.url, this._headers);

  final Map<String, String> _headers;

  @override
  Map<String, String> get headers => Map<String, String>.unmodifiable(_headers);

  @override
  http.ByteStream finalize() {
    super.finalize();
    return const http.ByteStream(Stream<List<int>>.empty());
  }
}

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('npf_http_test_');
    NativePrefetch.resetForTesting();
    NativePrefetchPlatform.instance = _FakePlatform(
      cacheDirPath: '${tempDir.path}/cache',
      configDirPath: '${tempDir.path}/config',
    );
    await NativePrefetch.attach(encryptBodiesAtRest: false);
  });

  tearDown(() async {
    NativePrefetch.resetForTesting();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  Future<void> seedEntry({
    required String method,
    required String url,
    required String body,
    Object? requestBody,
    String? requestContentType,
    List<String> varyHeaders = const <String>[],
    Map<String, String> requestHeaders = const <String, String>{},
    String source = 'android_wm',
  }) async {
    final CanonicalizedRequest canonical = RequestCanonicalizer.canonicalize(
      method: method,
      url: url,
      body: requestBody,
      contentType: requestContentType,
      varyHeaders: varyHeaders,
      requestHeaders: requestHeaders,
      prehashedUserScope: NativePrefetch.userScope,
    );
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    final NpfMetadata metadata = NpfMetadata(
      endpointId: 'http_ep',
      userScope: NativePrefetch.userScope,
      method: method,
      normalizedUrl: canonical.normalizedUrl,
      statusCode: 200,
      headers: const <String, List<String>>{
        'content-type': <String>['application/json'],
      },
      fetchedAtMs: nowMs - 3000,
      expiresAtMs: nowMs + 60000,
      source: source,
    );
    await NativePrefetch.store!.writeEntryAtomicForTesting(
      cacheKey: canonical.cacheKey,
      metadata: metadata,
      bodyBytes: Uint8List.fromList(utf8.encode(body)),
    );
  }

  test('cacheFirst serves cached response with diagnostic headers', () async {
    await seedEntry(
      method: 'GET',
      url: 'https://api.example.com/v1/items',
      body: '{"ok":true}',
    );

    int networkCalls = 0;
    final NativePrefetchHttpClient client = NativePrefetchHttpClient(
      inner: MockClient((_) async {
        networkCalls += 1;
        return http.Response('{"ok":false}', 200);
      }),
    );

    final http.Response res = await client.get(
      Uri.parse('https://api.example.com/v1/items'),
    );

    expect(networkCalls, 0);
    expect(res.statusCode, 200);
    expect(res.body, '{"ok":true}');
    expect(res.headers[NativePrefetchHeaders.statusHeader], 'hit');
    expect(res.headers[NativePrefetchHeaders.sourceHeader], 'android_wm');
    expect(
      int.parse(res.headers[NativePrefetchHeaders.ageHeader]!),
      greaterThanOrEqualTo(2),
    );
  });

  test('consumeOnce deletes entry after first hit', () async {
    await seedEntry(
      method: 'GET',
      url: 'https://api.example.com/v1/once',
      body: 'cached',
    );

    int networkCalls = 0;
    final NativePrefetchHttpClient client = NativePrefetchHttpClient(
      defaultPolicy: PrefetchPolicy.consumeOnce,
      inner: MockClient((_) async {
        networkCalls += 1;
        return http.Response('network', 200);
      }),
    );

    final http.Response first = await client.get(
      Uri.parse('https://api.example.com/v1/once'),
    );
    expect(first.body, 'cached');
    expect(networkCalls, 0);

    final http.Response second = await client.get(
      Uri.parse('https://api.example.com/v1/once'),
    );
    expect(second.body, 'network');
    expect(networkCalls, 1);
  });

  test('networkFirst falls back to cache on SocketException', () async {
    await seedEntry(
      method: 'GET',
      url: 'https://api.example.com/v1/offline',
      body: 'fallback-body',
      source: 'ios_bg_task',
    );

    final NativePrefetchHttpClient client = NativePrefetchHttpClient(
      defaultPolicy: PrefetchPolicy.networkFirst,
      inner: MockClient((_) async => throw const SocketException('offline')),
    );

    final http.Response res = await client.get(
      Uri.parse('https://api.example.com/v1/offline'),
    );

    expect(res.body, 'fallback-body');
    expect(res.headers[NativePrefetchHeaders.statusHeader], 'fallback-hit');
    expect(res.headers[NativePrefetchHeaders.sourceHeader], 'ios_bg_task');
  });

  test('cacheOnly throws NativePrefetchCacheMissException on miss', () async {
    final NativePrefetchHttpClient client = NativePrefetchHttpClient(
      defaultPolicy: PrefetchPolicy.cacheOnly,
      inner: MockClient((_) async => http.Response('network', 200)),
    );

    await expectLater(
      client.get(Uri.parse('https://api.example.com/v1/none')),
      throwsA(isA<NativePrefetchCacheMissException>()),
    );
  });

  test('unmodifiable request.headers with policy header does not throw and strips header', () async {
    Map<String, String>? seenHeaders;
    final NativePrefetchHttpClient client = NativePrefetchHttpClient(
      inner: MockClient.streaming((http.BaseRequest req, _) async {
        seenHeaders = Map<String, String>.from(req.headers);
        return http.StreamedResponse(
          Stream<List<int>>.value(utf8.encode('ok')),
          200,
        );
      }),
    );

    final _UnmodifiableHeaderRequest req = _UnmodifiableHeaderRequest(
      'GET',
      Uri.parse('https://api.example.com/v1/unmod'),
      <String, String>{
        NativePrefetch.policyHeader: PrefetchPolicy.networkOnly.wireValue,
        'Accept-Language': 'en-US',
      },
    );

    final http.StreamedResponse res = await client.send(req);
    expect(res.statusCode, 200);
    expect(seenHeaders, isNotNull);
    expect(
      seenHeaders!.keys.map((String k) => k.toLowerCase()),
      isNot(contains(NativePrefetchHeaders.policyHeader)),
    );
    expect(seenHeaders!['Accept-Language'], 'en-US');
  });
}
