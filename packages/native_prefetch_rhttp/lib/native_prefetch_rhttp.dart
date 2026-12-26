/// `rhttp` interceptor adapter for `native_prefetch`.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:native_prefetch/native_prefetch.dart';
import 'package:rhttp/rhttp.dart';

/// `rhttp` interceptor that resolves fresh `.npf` disk cache entries before
/// sending network requests (`docs/SPEC.md` §10.2).
class NativePrefetchRhttpInterceptor extends SimpleInterceptor {
  NativePrefetchRhttpInterceptor({
    this.defaultPolicy = PrefetchPolicy.cacheFirst,
    this.varyHeaders = const <String>[],
  });

  final PrefetchPolicy defaultPolicy;
  final List<String> varyHeaders;

  static const String _extraCacheKey = '__native_prefetch_cache_key';
  static const String _extraPolicy = '__native_prefetch_policy';

  @override
  Future<InterceptorResult<HttpRequest>> beforeRequest(
    HttpRequest request,
  ) async {
    final ({PrefetchPolicy policy, HttpRequest sanitizedRequest}) extracted =
        _extractAndStripPolicy(request);
    final PrefetchPolicy policy = extracted.policy;
    final HttpRequest sanitized = extracted.sanitizedRequest;

    if (policy == PrefetchPolicy.networkOnly) {
      return Interceptor.next(sanitized);
    }

    final String method = sanitized.method.value.trim().toUpperCase();
    if (method != 'GET' && method != 'HEAD' && method != 'POST') {
      return Interceptor.next(sanitized);
    }

    final CanonicalizedRequest? canonical = _canonicalizeRequest(sanitized);
    if (canonical == null) {
      return Interceptor.next(sanitized);
    }

    sanitized.additionalData[_extraCacheKey] = canonical.cacheKey;
    sanitized.additionalData[_extraPolicy] = policy;

    if (policy == PrefetchPolicy.networkFirst) {
      return Interceptor.next(sanitized);
    }

    final NpfReadResult result = await NativePrefetch.readCachedEntry(
      canonical.cacheKey,
      consumeOnce: policy == PrefetchPolicy.consumeOnce,
    );

    if (result.isHit && result.entry != null) {
      return Interceptor.resolve(
        _buildResponse(
          request: sanitized,
          entry: result.entry!,
          statusValue: 'hit',
        ),
      );
    }

    if (policy == PrefetchPolicy.cacheOnly) {
      throw NativePrefetchCacheMissException(
        url: _effectiveUrl(sanitized),
        cacheKey: canonical.cacheKey,
      );
    }

    return Interceptor.next(sanitized);
  }

  @override
  Future<InterceptorResult<RhttpException>> onError(
    RhttpException exception,
  ) async {
    final Object? policyObj = exception.request.additionalData[_extraPolicy];
    final Object? cacheKeyObj =
        exception.request.additionalData[_extraCacheKey];
    if (policyObj == PrefetchPolicy.networkFirst && cacheKeyObj is String) {
      final NpfReadResult result = await NativePrefetch.readCachedEntry(
        cacheKeyObj,
      );
      if (result.isHit && result.entry != null) {
        return Interceptor.resolve(
          _buildResponse(
            request: exception.request,
            entry: result.entry!,
            statusValue: 'fallback-hit',
          ),
        );
      }
    }
    return Interceptor.next(exception);
  }

  ({PrefetchPolicy policy, HttpRequest sanitizedRequest})
  _extractAndStripPolicy(HttpRequest request) {
    final HttpHeaders? headers = request.headers;
    if (headers == null) {
      return (policy: defaultPolicy, sanitizedRequest: request);
    }
    String? rawPolicy;
    final Map<String, List<String>> mapList = headers.toMapList();
    for (final MapEntry<String, List<String>> entry in mapList.entries) {
      if (entry.key.toLowerCase() == NativePrefetchHeaders.policyHeader) {
        rawPolicy = entry.value.isNotEmpty ? entry.value.first : null;
        break;
      }
    }
    final PrefetchPolicy policy =
        PrefetchPolicy.tryParse(rawPolicy) ?? defaultPolicy;
    if (rawPolicy == null) {
      return (policy: policy, sanitizedRequest: request);
    }
    final HttpRequest sanitized = request.copyWith(
      headers: headers.copyWithoutRaw(NativePrefetchHeaders.policyHeader),
    );
    return (policy: policy, sanitizedRequest: sanitized);
  }

  String _effectiveUrl(HttpRequest request) {
    final Map<String, String>? query = request.query;
    final List<(String, String)>? queryRaw = request.queryRaw;
    if ((query == null || query.isEmpty) &&
        (queryRaw == null || queryRaw.isEmpty)) {
      return request.url;
    }
    final Uri base = Uri.parse(request.url);
    final List<String> parts = <String>[];
    if (base.hasQuery && base.query.isNotEmpty) {
      parts.add(base.query);
    }
    if (query != null) {
      for (final MapEntry<String, String> entry in query.entries) {
        parts.add(
          '${Uri.encodeQueryComponent(entry.key)}=${Uri.encodeQueryComponent(entry.value)}',
        );
      }
    }
    if (queryRaw != null) {
      for (final (String k, String v) in queryRaw) {
        parts.add(
          '${Uri.encodeQueryComponent(k)}=${Uri.encodeQueryComponent(v)}',
        );
      }
    }
    final String withoutQuery = base.replace(query: '').toString();
    final String cleanBase = withoutQuery.endsWith('?')
        ? withoutQuery.substring(0, withoutQuery.length - 1)
        : withoutQuery;
    return '$cleanBase?${parts.join('&')}';
  }

  CanonicalizedRequest? _canonicalizeRequest(HttpRequest request) {
    final Map<String, String> mergedHeaders = <String, String>{
      ...NativePrefetch.defaultHeaders,
    };
    String? contentType;
    final HttpHeaders? headers = request.headers;
    if (headers != null) {
      for (final MapEntry<String, List<String>> entry
          in headers.toMapList().entries) {
        final String joined = entry.value.join(', ');
        mergedHeaders[entry.key] = joined;
        if (entry.key.toLowerCase() == 'content-type' && joined.isNotEmpty) {
          contentType = joined;
        }
      }
    }

    Object? body;
    final HttpBody? rawBody = request.body;
    if (rawBody is HttpBodyJson) {
      body = rawBody.json;
      contentType ??= 'application/json';
    } else if (rawBody is HttpBodyText) {
      body = rawBody.text;
    } else if (rawBody is HttpBodyBytes) {
      body = rawBody.bytes;
    }

    try {
      return RequestCanonicalizer.canonicalize(
        method: request.method.value,
        url: _effectiveUrl(request),
        body: body,
        contentType: contentType,
        varyHeaders: varyHeaders,
        requestHeaders: mergedHeaders,
        prehashedUserScope: NativePrefetch.userScope,
      );
    } catch (_) {
      return null;
    }
  }

  HttpResponse _buildResponse({
    required HttpRequest request,
    required NpfEntry entry,
    required String statusValue,
  }) {
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    final List<(String, String)> headers = <(String, String)>[];
    for (final MapEntry<String, List<String>> h
        in entry.metadata.headers.entries) {
      for (final String value in h.value) {
        headers.add((h.key, value));
      }
    }
    headers.add((NativePrefetchHeaders.statusHeader, statusValue));
    headers.add((NativePrefetchHeaders.sourceHeader, entry.metadata.source));
    headers.add((
      NativePrefetchHeaders.ageHeader,
      entry.metadata.ageSeconds(nowMs).toString(),
    ));

    return switch (request.expectBody) {
      HttpExpectBody.text => HttpTextResponse(
        remoteIp: null,
        request: request,
        version: HttpVersion.http1_1,
        statusCode: entry.metadata.statusCode,
        headers: headers,
        body: utf8.decode(entry.bodyBytes, allowMalformed: true),
      ),
      HttpExpectBody.bytes => HttpBytesResponse(
        remoteIp: null,
        request: request,
        version: HttpVersion.http1_1,
        statusCode: entry.metadata.statusCode,
        headers: headers,
        body: entry.bodyBytes,
      ),
      HttpExpectBody.stream => HttpStreamResponse(
        remoteIp: null,
        request: request,
        version: HttpVersion.http1_1,
        statusCode: entry.metadata.statusCode,
        headers: headers,
        body: Stream<Uint8List>.value(entry.bodyBytes),
      ),
    };
  }
}
