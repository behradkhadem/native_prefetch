import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:native_prefetch/native_prefetch.dart';
import 'package:native_prefetch/native_prefetch_platform_interface.dart';
import 'package:native_prefetch_dio/native_prefetch_dio.dart';

class _FakePlatform extends NativePrefetchPlatform {
  _FakePlatform({
    required this.cacheDirPath,
    required this.configDirPath,
    this.dekBytes,
  });

  final String cacheDirPath;
  final String configDirPath;
  final Uint8List? dekBytes;

  @override
  Future<AttachResult> attach(AttachRequest request) async {
    return AttachResult(
      cacheDirPath: cacheDirPath,
      configDirPath: configDirPath,
      unwrappedDekBytes: request.encryptBodiesAtRest ? dekBytes : null,
    );
  }
}

class _FakeHttpClientAdapter implements HttpClientAdapter {
  _FakeHttpClientAdapter(this._handler);

  final Future<ResponseBody> Function(RequestOptions options) _handler;
  int callCount = 0;
  RequestOptions? lastOptions;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    callCount += 1;
    lastOptions = options;
    return _handler(options);
  }

  @override
  void close({bool force = false}) {}
}

class _SampleDto {
  const _SampleDto(this.b, this.a);

  final int b;
  final String a;

  Map<String, Object?> toJson() => <String, Object?>{'b': b, 'a': a};
}

void main() {
  late Directory tempDir;
  late Uint8List dekBytes;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('npf_dio_test_');
    dekBytes = Uint8List.fromList(List<int>.generate(32, (int i) => i + 1));
    NativePrefetch.resetForTesting();
    NativePrefetchPlatform.instance = _FakePlatform(
      cacheDirPath: '${tempDir.path}/cache',
      configDirPath: '${tempDir.path}/config',
      dekBytes: dekBytes,
    );
    await NativePrefetch.attach(encryptBodiesAtRest: true);
  });

  tearDown(() async {
    NativePrefetch.resetForTesting();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  Future<String> seedEntry({
    required String method,
    required String url,
    required Object jsonBody,
    Object? requestBody,
    String? requestContentType,
    List<String> varyHeaders = const <String>[],
    Map<String, String> requestHeaders = const <String, String>{},
    String source = 'ios_nse',
    bool encrypt = true,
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
      endpointId: 'test_ep',
      userScope: NativePrefetch.userScope,
      method: method,
      normalizedUrl: canonical.normalizedUrl,
      statusCode: 200,
      headers: const <String, List<String>>{
        'content-type': <String>['application/json; charset=utf-8'],
      },
      fetchedAtMs: nowMs - 5000,
      expiresAtMs: nowMs + 60000,
      source: source,
    );
    await NativePrefetch.store!.writeEntryAtomicForTesting(
      cacheKey: canonical.cacheKey,
      metadata: metadata,
      bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(jsonBody))),
      dekBytes: encrypt ? dekBytes : null,
    );
    return canonical.cacheKey;
  }

  test('cacheFirst returns cached hit with diagnostic headers without network', () async {
    await seedEntry(
      method: 'GET',
      url: 'https://api.example.com/v1/feed?b=2&a=1',
      jsonBody: <String, Object?>{'cached': true},
    );

    final _FakeHttpClientAdapter adapter = _FakeHttpClientAdapter(
      (_) async => ResponseBody.fromString('{"cached":false}', 200),
    );
    final Dio dio = Dio()
      ..httpClientAdapter = adapter
      ..interceptors.add(NativePrefetchDioInterceptor());

    final Response<dynamic> res = await dio.get<dynamic>(
      'https://api.example.com/v1/feed?a=1&b=2',
    );

    expect(adapter.callCount, 0);
    expect(res.statusCode, 200);
    expect(res.data, <String, Object?>{'cached': true});
    expect(res.headers.value(NativePrefetchHeaders.statusHeader), 'hit');
    expect(res.headers.value(NativePrefetchHeaders.sourceHeader), 'ios_nse');
    expect(
      int.parse(res.headers.value(NativePrefetchHeaders.ageHeader)!),
      greaterThanOrEqualTo(4),
    );
  });

  test('consumeOnce deletes entry after first hit and falls through on second', () async {
    await seedEntry(
      method: 'GET',
      url: 'https://api.example.com/v1/once',
      jsonBody: <String, Object?>{'from': 'cache'},
    );

    final _FakeHttpClientAdapter adapter = _FakeHttpClientAdapter(
      (_) async => ResponseBody.fromString(
        '{"from":"network"}',
        200,
        headers: const <String, List<String>>{
          'content-type': <String>['application/json'],
        },
      ),
    );
    final Dio dio = Dio()
      ..httpClientAdapter = adapter
      ..interceptors.add(
        NativePrefetchDioInterceptor(defaultPolicy: PrefetchPolicy.consumeOnce),
      );

    final Response<dynamic> first = await dio.get<dynamic>(
      'https://api.example.com/v1/once',
    );
    expect(first.data, <String, Object?>{'from': 'cache'});
    expect(adapter.callCount, 0);

    final Response<dynamic> second = await dio.get<dynamic>(
      'https://api.example.com/v1/once',
    );
    expect(second.data, <String, Object?>{'from': 'network'});
    expect(adapter.callCount, 1);
  });

  test('networkFirst falls back to cache on connectionError with fallback-hit', () async {
    await seedEntry(
      method: 'GET',
      url: 'https://api.example.com/v1/profile',
      jsonBody: <String, Object?>{'offline': true},
      source: 'android_push',
    );

    final _FakeHttpClientAdapter adapter = _FakeHttpClientAdapter((
      RequestOptions options,
    ) async {
      throw DioException.connectionError(
        requestOptions: options,
        reason: 'offline',
      );
    });
    final Dio dio = Dio()
      ..httpClientAdapter = adapter
      ..interceptors.add(
        NativePrefetchDioInterceptor(defaultPolicy: PrefetchPolicy.networkFirst),
      );

    final Response<dynamic> res = await dio.get<dynamic>(
      'https://api.example.com/v1/profile',
    );

    expect(adapter.callCount, 1);
    expect(res.data, <String, Object?>{'offline': true});
    expect(res.headers.value(NativePrefetchHeaders.statusHeader), 'fallback-hit');
    expect(res.headers.value(NativePrefetchHeaders.sourceHeader), 'android_push');
  });

  test('cacheOnly rejects with NativePrefetchCacheMissException on miss', () async {
    final _FakeHttpClientAdapter adapter = _FakeHttpClientAdapter(
      (_) async => ResponseBody.fromString('{}', 200),
    );
    final Dio dio = Dio()
      ..httpClientAdapter = adapter
      ..interceptors.add(
        NativePrefetchDioInterceptor(defaultPolicy: PrefetchPolicy.cacheOnly),
      );

    await expectLater(
      dio.get<dynamic>('https://api.example.com/v1/missing'),
      throwsA(
        isA<DioException>().having(
          (DioException e) => e.error,
          'error',
          isA<NativePrefetchCacheMissException>(),
        ),
      ),
    );
    expect(adapter.callCount, 0);
  });

  test('networkOnly override header is stripped before reaching network', () async {
    await seedEntry(
      method: 'GET',
      url: 'https://api.example.com/v1/live',
      jsonBody: <String, Object?>{'from': 'cache'},
    );

    final _FakeHttpClientAdapter adapter = _FakeHttpClientAdapter(
      (_) async => ResponseBody.fromString(
        '{"from":"network"}',
        200,
        headers: const <String, List<String>>{
          'content-type': <String>['application/json'],
        },
      ),
    );
    final Dio dio = Dio()
      ..httpClientAdapter = adapter
      ..interceptors.add(NativePrefetchDioInterceptor());

    final Response<dynamic> res = await dio.get<dynamic>(
      'https://api.example.com/v1/live',
      options: Options(
        headers: <String, Object?>{
          NativePrefetch.policyHeader: PrefetchPolicy.networkOnly.wireValue,
        },
      ),
    );

    expect(adapter.callCount, 1);
    expect(res.data, <String, Object?>{'from': 'network'});
    expect(
      adapter.lastOptions?.headers.keys.map((String k) => k.toLowerCase()),
      isNot(contains(NativePrefetchHeaders.policyHeader)),
    );
  });

  test('POST JSON canonicalizes DTO with toJson() via RFC 8785 JCS', () async {
    await seedEntry(
      method: 'POST',
      url: 'https://api.example.com/v1/query',
      requestBody: <String, Object?>{'a': 'hello', 'b': 42},
      requestContentType: 'application/json',
      jsonBody: <String, Object?>{'ok': true},
    );

    final _FakeHttpClientAdapter adapter = _FakeHttpClientAdapter(
      (_) async => ResponseBody.fromString('{"ok":false}', 200),
    );
    final Dio dio = Dio()
      ..httpClientAdapter = adapter
      ..interceptors.add(NativePrefetchDioInterceptor());

    final Response<dynamic> res = await dio.post<dynamic>(
      'https://api.example.com/v1/query',
      data: const _SampleDto(42, 'hello'),
      options: Options(contentType: 'application/json'),
    );

    expect(adapter.callCount, 0);
    expect(res.data, <String, Object?>{'ok': true});
  });

  test('> 50 KB encrypted JSON payload decodes cleanly via Isolate.run', () async {
    final String bigText = 'x' * 70000;
    await seedEntry(
      method: 'GET',
      url: 'https://api.example.com/v1/large',
      jsonBody: <String, Object?>{'payload': bigText},
      encrypt: true,
    );

    final _FakeHttpClientAdapter adapter = _FakeHttpClientAdapter(
      (_) async => ResponseBody.fromString('{}', 200),
    );
    final Dio dio = Dio()
      ..httpClientAdapter = adapter
      ..interceptors.add(NativePrefetchDioInterceptor());

    final Response<dynamic> res = await dio.get<dynamic>(
      'https://api.example.com/v1/large',
    );

    expect(adapter.callCount, 0);
    expect((res.data as Map<String, dynamic>)['payload'], bigText);
  });
}
