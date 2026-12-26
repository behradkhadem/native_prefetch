import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:native_prefetch/native_prefetch.dart';
import 'package:native_prefetch/native_prefetch_platform_interface.dart';
import 'package:native_prefetch_rhttp/native_prefetch_rhttp.dart';
import 'package:rhttp/rhttp.dart';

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

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('npf_rhttp_test_');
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
    String source = 'ios_silent_push',
  }) async {
    final CanonicalizedRequest canonical = RequestCanonicalizer.canonicalize(
      method: method,
      url: url,
      body: requestBody,
      contentType: requestContentType,
      prehashedUserScope: NativePrefetch.userScope,
    );
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    final NpfMetadata metadata = NpfMetadata(
      endpointId: 'rhttp_ep',
      userScope: NativePrefetch.userScope,
      method: method,
      normalizedUrl: canonical.normalizedUrl,
      statusCode: 200,
      headers: const <String, List<String>>{
        'content-type': <String>['application/json'],
        'x-multi': <String>['v1', 'v2'],
      },
      fetchedAtMs: nowMs - 2000,
      expiresAtMs: nowMs + 60000,
      source: source,
    );
    await NativePrefetch.store!.writeEntryAtomicForTesting(
      cacheKey: canonical.cacheKey,
      metadata: metadata,
      bodyBytes: Uint8List.fromList(utf8.encode(body)),
    );
  }

  test('resolves HttpExpectBody.text, .bytes, and .stream with multi-value headers', () async {
    await seedEntry(
      method: 'GET',
      url: 'https://api.example.com/v1/data?a=1',
      body: '{"ok":true}',
    );

    final NativePrefetchRhttpInterceptor interceptor =
        NativePrefetchRhttpInterceptor();

    // text
    final InterceptorResult<HttpRequest> textRes = await interceptor
        .beforeRequest(
          HttpRequest(
            url: 'https://api.example.com/v1/data',
            query: const <String, String>{'a': '1'},
            expectBody: HttpExpectBody.text,
          ),
        );
    expect(textRes, isA<InterceptorResolveResult<HttpRequest>>());
    final HttpResponse textHttp =
        (textRes as InterceptorResolveResult<HttpRequest>).response;
    expect(textHttp, isA<HttpTextResponse>());
    expect((textHttp as HttpTextResponse).body, '{"ok":true}');
    expect(textHttp.headerMapList['x-multi'], <String>['v1', 'v2']);
    expect(textHttp.headerMap[NativePrefetchHeaders.statusHeader], 'hit');
    expect(
      textHttp.headerMap[NativePrefetchHeaders.sourceHeader],
      'ios_silent_push',
    );

    // bytes
    final InterceptorResult<HttpRequest> bytesRes = await interceptor
        .beforeRequest(
          HttpRequest(
            url: 'https://api.example.com/v1/data?a=1',
            expectBody: HttpExpectBody.bytes,
          ),
        );
    final HttpResponse bytesHttp =
        (bytesRes as InterceptorResolveResult<HttpRequest>).response;
    expect(bytesHttp, isA<HttpBytesResponse>());
    expect(utf8.decode((bytesHttp as HttpBytesResponse).body), '{"ok":true}');

    // stream
    final InterceptorResult<HttpRequest> streamRes = await interceptor
        .beforeRequest(
          HttpRequest(
            url: 'https://api.example.com/v1/data?a=1',
            expectBody: HttpExpectBody.stream,
          ),
        );
    final HttpResponse streamHttp =
        (streamRes as InterceptorResolveResult<HttpRequest>).response;
    expect(streamHttp, isA<HttpStreamResponse>());
    final List<Uint8List> chunks = await (streamHttp as HttpStreamResponse).body
        .toList();
    expect(utf8.decode(chunks.expand((Uint8List c) => c).toList()), '{"ok":true}');
  });

  test('networkOnly strips x-native-prefetch-policy and returns InterceptorNextResult', () async {
    await seedEntry(
      method: 'GET',
      url: 'https://api.example.com/v1/live',
      body: 'cached',
    );

    final NativePrefetchRhttpInterceptor interceptor =
        NativePrefetchRhttpInterceptor();
    final InterceptorResult<HttpRequest> res = await interceptor.beforeRequest(
      HttpRequest(
        url: 'https://api.example.com/v1/live',
        headers: const HttpHeaders.rawMap(<String, String>{
          NativePrefetchHeaders.policyHeader: 'networkOnly',
          'Accept': 'application/json',
        }),
      ),
    );

    expect(res, isA<InterceptorNextResult<HttpRequest>>());
    final HttpRequest nextReq = (res as InterceptorNextResult<HttpRequest>).value!;
    expect(
      nextReq.headers!.toMapList().keys.map((String k) => k.toLowerCase()),
      isNot(contains(NativePrefetchHeaders.policyHeader)),
    );
    expect(nextReq.headers!.toMapList()['Accept'], <String>['application/json']);
  });

  test('networkFirst falls back to cache in onError with fallback-hit', () async {
    await seedEntry(
      method: 'GET',
      url: 'https://api.example.com/v1/fallback',
      body: '{"offline":true}',
    );

    final NativePrefetchRhttpInterceptor interceptor =
        NativePrefetchRhttpInterceptor(
          defaultPolicy: PrefetchPolicy.networkFirst,
        );
    final HttpRequest req = HttpRequest(
      url: 'https://api.example.com/v1/fallback',
      expectBody: HttpExpectBody.text,
    );
    final InterceptorResult<HttpRequest> before = await interceptor
        .beforeRequest(req);
    expect(before, isA<InterceptorNextResult<HttpRequest>>());

    final HttpRequest forwarded =
        (before as InterceptorNextResult<HttpRequest>).value!;
    final InterceptorResult<RhttpException> onErr = await interceptor.onError(
      RhttpConnectionException(forwarded, 'offline'),
    );
    expect(onErr, isA<InterceptorResolveResult<RhttpException>>());
    final HttpResponse resolved =
        (onErr as InterceptorResolveResult<RhttpException>).response;
    expect((resolved as HttpTextResponse).body, '{"offline":true}');
    expect(
      resolved.headerMap[NativePrefetchHeaders.statusHeader],
      'fallback-hit',
    );
  });

  test('POST HttpBody.json canonicalizes via RFC 8785 JCS and cacheOnly throws on miss', () async {
    await seedEntry(
      method: 'POST',
      url: 'https://api.example.com/v1/search',
      requestBody: <String, Object?>{'a': 1, 'b': 2},
      requestContentType: 'application/json',
      body: '{"results":[]}',
    );

    final NativePrefetchRhttpInterceptor interceptor =
        NativePrefetchRhttpInterceptor();
    final InterceptorResult<HttpRequest> hit = await interceptor.beforeRequest(
      HttpRequest(
        method: HttpMethod.post,
        url: 'https://api.example.com/v1/search',
        body: const HttpBody.json(<String, Object?>{'b': 2, 'a': 1}),
        expectBody: HttpExpectBody.text,
      ),
    );
    expect(hit, isA<InterceptorResolveResult<HttpRequest>>());

    final NativePrefetchRhttpInterceptor cacheOnly =
        NativePrefetchRhttpInterceptor(defaultPolicy: PrefetchPolicy.cacheOnly);
    await expectLater(
      cacheOnly.beforeRequest(
        HttpRequest(url: 'https://api.example.com/v1/missing'),
      ),
      throwsA(isA<NativePrefetchCacheMissException>()),
    );
  });
}
