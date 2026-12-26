/// `dio` interceptor adapter for `native_prefetch`.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:native_prefetch/native_prefetch.dart';

/// Intercepts `GET`, `HEAD`, and allowlisted `POST` requests to resolve fresh
/// `.npf` disk cache entries before hitting the network (`docs/SPEC.md` §10).
class NativePrefetchDioInterceptor extends Interceptor {
  NativePrefetchDioInterceptor({
    this.defaultPolicy = PrefetchPolicy.cacheFirst,
    this.writeThroughOnNetwork = false,
    this.writeThroughTtlSeconds = 300,
    this.varyHeaders = const <String>[],
    this.allowlistedPostPaths,
  });

  /// Default cache policy when [NativePrefetch.policyHeader] is absent.
  final PrefetchPolicy defaultPolicy;

  /// When `true`, `200 OK` network responses are written through to `.npf`
  /// via [NativePrefetch.writeEntry] (wrapped in iOS `beginBackgroundTask`).
  final bool writeThroughOnNetwork;

  /// TTL in seconds used when [writeThroughOnNetwork] persists a response.
  final int writeThroughTtlSeconds;

  /// Header names included in deterministic `Vary` key canonicalization.
  final List<String> varyHeaders;

  /// Optional path allowlist for `POST` interception. When `null`, all `POST`
  /// requests with serializable bodies are eligible.
  final Set<String>? allowlistedPostPaths;

  static const String _extraCacheKey = '__native_prefetch_cache_key';
  static const String _extraPolicy = '__native_prefetch_policy';
  static const String _extraFromCache = '__native_prefetch_from_cache';

  @override
  Future<void> onRequest(
    RequestOptions options,
    RequestInterceptorHandler handler,
  ) async {
    final PrefetchPolicy policy = _extractAndStripPolicy(options);
    if (policy == PrefetchPolicy.networkOnly) {
      handler.next(options);
      return;
    }

    final String method = options.method.trim().toUpperCase();
    if (!_isCacheableMethod(method, options.uri.path)) {
      handler.next(options);
      return;
    }

    final CanonicalizedRequest? canonical = _canonicalizeOptions(options);
    if (canonical == null) {
      handler.next(options);
      return;
    }

    options.extra[_extraCacheKey] = canonical.cacheKey;
    options.extra[_extraPolicy] = policy;

    if (policy == PrefetchPolicy.networkFirst) {
      handler.next(options);
      return;
    }

    final NpfReadResult result = await NativePrefetch.readCachedEntry(
      canonical.cacheKey,
      consumeOnce: policy == PrefetchPolicy.consumeOnce,
    );

    if (result.isHit && result.entry != null) {
      final Response<dynamic> response = await _buildResponse(
        options: options,
        entry: result.entry!,
        statusValue: 'hit',
      );
      options.extra[_extraFromCache] = true;
      handler.resolve(response);
      return;
    }

    if (policy == PrefetchPolicy.cacheOnly) {
      handler.reject(
        DioException(
          requestOptions: options,
          type: DioExceptionType.unknown,
          error: NativePrefetchCacheMissException(
            url: options.uri.toString(),
            cacheKey: canonical.cacheKey,
          ),
        ),
      );
      return;
    }

    handler.next(options);
  }

  @override
  Future<void> onError(
    DioException err,
    ErrorInterceptorHandler handler,
  ) async {
    final Object? policyObj = err.requestOptions.extra[_extraPolicy];
    final Object? cacheKeyObj = err.requestOptions.extra[_extraCacheKey];
    if (policyObj == PrefetchPolicy.networkFirst &&
        cacheKeyObj is String &&
        _isFallbackError(err.type)) {
      final NpfReadResult result = await NativePrefetch.readCachedEntry(
        cacheKeyObj,
      );
      if (result.isHit && result.entry != null) {
        final Response<dynamic> response = await _buildResponse(
          options: err.requestOptions,
          entry: result.entry!,
          statusValue: 'fallback-hit',
        );
        err.requestOptions.extra[_extraFromCache] = true;
        handler.resolve(response);
        return;
      }
    }
    handler.next(err);
  }

  @override
  Future<void> onResponse(
    Response<dynamic> response,
    ResponseInterceptorHandler handler,
  ) async {
    final bool fromCache =
        response.requestOptions.extra[_extraFromCache] == true;
    final Object? cacheKeyObj = response.requestOptions.extra[_extraCacheKey];
    if (writeThroughOnNetwork &&
        !fromCache &&
        cacheKeyObj is String &&
        response.statusCode == 200) {
      final Uint8List? bodyBytes = _encodeResponseBodyBytes(response.data);
      if (bodyBytes != null) {
        final int nowMs = DateTime.now().millisecondsSinceEpoch;
        final Map<String, List<String>> headers = <String, List<String>>{};
        response.headers.forEach((String name, List<String> values) {
          headers[name.toLowerCase()] = List<String>.from(values);
        });
        final NpfMetadata metadata = NpfMetadata(
          endpointId: 'foreground_dio',
          userScope: NativePrefetch.userScope,
          method: response.requestOptions.method.trim().toUpperCase(),
          normalizedUrl: RequestCanonicalizer.normalizeUrl(
            response.requestOptions.uri.toString(),
          ),
          statusCode: response.statusCode ?? 200,
          headers: headers,
          etag: response.headers.value('etag'),
          lastModified: response.headers.value('last-modified'),
          fetchedAtMs: nowMs,
          expiresAtMs: nowMs + (writeThroughTtlSeconds * 1000),
          source: NativePrefetchSource.foreground.wireValue,
        );
        unawaited(
          NativePrefetch.writeEntry(
            cacheKey: cacheKeyObj,
            metadata: metadata,
            bodyBytes: bodyBytes,
          ).catchError((Object _) {}),
        );
      }
    }
    handler.next(response);
  }

  PrefetchPolicy _extractAndStripPolicy(RequestOptions options) {
    String? matchedKey;
    String? rawValue;
    for (final MapEntry<String, dynamic> entry in options.headers.entries) {
      if (entry.key.toLowerCase() == NativePrefetchHeaders.policyHeader) {
        matchedKey = entry.key;
        rawValue = entry.value?.toString();
        break;
      }
    }
    if (matchedKey != null) {
      options.headers.remove(matchedKey);
    }
    return PrefetchPolicy.tryParse(rawValue) ?? defaultPolicy;
  }

  bool _isCacheableMethod(String method, String path) {
    if (method == 'GET' || method == 'HEAD') {
      return true;
    }
    if (method == 'POST') {
      final Set<String>? allowlist = allowlistedPostPaths;
      return allowlist == null || allowlist.contains(path);
    }
    return false;
  }

  CanonicalizedRequest? _canonicalizeOptions(RequestOptions options) {
    final Map<String, String> mergedHeaders = <String, String>{
      ...NativePrefetch.defaultHeaders,
    };
    String? contentType = options.contentType;
    for (final MapEntry<String, dynamic> entry in options.headers.entries) {
      final String value = entry.value?.toString() ?? '';
      mergedHeaders[entry.key] = value;
      if (entry.key.toLowerCase() == 'content-type' && value.isNotEmpty) {
        contentType = value;
      }
    }

    final Object? normalizedBody = _normalizeDioBody(options.data);
    if (contentType == null &&
        (normalizedBody is Map || normalizedBody is List)) {
      contentType = 'application/json';
    }

    try {
      return RequestCanonicalizer.canonicalize(
        method: options.method,
        url: options.uri.toString(),
        body: normalizedBody,
        contentType: contentType,
        varyHeaders: varyHeaders,
        requestHeaders: mergedHeaders,
        prehashedUserScope: NativePrefetch.userScope,
      );
    } catch (_) {
      return null;
    }
  }

  Object? _normalizeDioBody(Object? data) {
    if (data == null ||
        data is Map ||
        data is List<Object?> ||
        data is String ||
        data is Uint8List ||
        data is List<int>) {
      return data;
    }
    try {
      // Support DTOs exposing `toJson()` (`docs/SPEC.md` §10.2).
      final dynamic dyn = data;
      // ignore: avoid_dynamic_calls
      return dyn.toJson() as Object?;
    } catch (_) {
      return data.toString();
    }
  }

  Future<Response<dynamic>> _buildResponse({
    required RequestOptions options,
    required NpfEntry entry,
    required String statusValue,
  }) async {
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    final Map<String, List<String>> headerMap = <String, List<String>>{
      for (final MapEntry<String, List<String>> h
          in entry.metadata.headers.entries)
        h.key: List<String>.from(h.value),
      NativePrefetchHeaders.statusHeader: <String>[statusValue],
      NativePrefetchHeaders.sourceHeader: <String>[entry.metadata.source],
      NativePrefetchHeaders.ageHeader: <String>[
        entry.metadata.ageSeconds(nowMs).toString(),
      ],
    };

    final dynamic decodedData = await _decodeResponseData(
      options: options,
      entry: entry,
    );

    return Response<dynamic>(
      requestOptions: options,
      data: decodedData,
      statusCode: entry.metadata.statusCode,
      headers: Headers.fromMap(headerMap),
    );
  }

  Future<dynamic> _decodeResponseData({
    required RequestOptions options,
    required NpfEntry entry,
  }) async {
    switch (options.responseType) {
      case ResponseType.bytes:
        return entry.bodyBytes;
      case ResponseType.plain:
        return utf8.decode(entry.bodyBytes, allowMalformed: true);
      case ResponseType.stream:
        return ResponseBody.fromBytes(
          entry.bodyBytes,
          entry.metadata.statusCode,
          headers: entry.metadata.headers,
        );
      case ResponseType.json:
        final List<String>? ctValues = entry.metadata.headers['content-type'];
        final String? ct = ctValues != null && ctValues.isNotEmpty
            ? ctValues.first
            : null;
        if (ct == null || RequestCanonicalizer.isJsonContentType(ct)) {
          try {
            return await NpfCodec.decodeJsonBody(entry.bodyBytes);
          } catch (_) {
            return utf8.decode(entry.bodyBytes, allowMalformed: true);
          }
        }
        return utf8.decode(entry.bodyBytes, allowMalformed: true);
    }
  }

  bool _isFallbackError(DioExceptionType type) {
    return type == DioExceptionType.connectionError ||
        type == DioExceptionType.connectionTimeout ||
        type == DioExceptionType.receiveTimeout ||
        type == DioExceptionType.sendTimeout;
  }

  Uint8List? _encodeResponseBodyBytes(dynamic data) {
    if (data == null) {
      return Uint8List(0);
    }
    if (data is Uint8List) {
      return data;
    }
    if (data is List<int>) {
      return Uint8List.fromList(data);
    }
    if (data is String) {
      return Uint8List.fromList(utf8.encode(data));
    }
    try {
      return Uint8List.fromList(utf8.encode(jsonEncode(data)));
    } catch (_) {
      return null;
    }
  }
}
