/// `package:http` client wrapper for `native_prefetch`.
library;

import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:native_prefetch/native_prefetch.dart';

/// Wraps an inner [http.Client] to serve fresh `.npf` cache hits before
/// issuing network requests (`docs/SPEC.md` §10.2).
class NativePrefetchHttpClient extends http.BaseClient {
  NativePrefetchHttpClient({
    required this.inner,
    this.defaultPolicy = PrefetchPolicy.cacheFirst,
    this.varyHeaders = const <String>[],
  });

  final http.Client inner;
  final PrefetchPolicy defaultPolicy;
  final List<String> varyHeaders;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    // Clone headers into a mutable map first to avoid UnsupportedError on
    // unmodifiable request header maps (`docs/SPEC.md` §10.2).
    final Map<String, String> clonedHeaders = Map<String, String>.from(
      request.headers,
    );
    String? policyHeaderKey;
    String? rawPolicy;
    for (final MapEntry<String, String> entry in clonedHeaders.entries) {
      if (entry.key.toLowerCase() == NativePrefetchHeaders.policyHeader) {
        policyHeaderKey = entry.key;
        rawPolicy = entry.value;
        break;
      }
    }
    if (policyHeaderKey != null) {
      clonedHeaders.remove(policyHeaderKey);
    }

    final PrefetchPolicy policy =
        PrefetchPolicy.tryParse(rawPolicy) ?? defaultPolicy;
    final http.BaseRequest outgoingRequest = policyHeaderKey != null
        ? _cloneRequestWithHeaders(request, clonedHeaders)
        : request;

    if (policy == PrefetchPolicy.networkOnly) {
      return inner.send(outgoingRequest);
    }

    final String method = request.method.trim().toUpperCase();
    if (method != 'GET' && method != 'HEAD' && method != 'POST') {
      return inner.send(outgoingRequest);
    }

    final CanonicalizedRequest? canonical = _canonicalizeRequest(
      request: request,
      clonedHeaders: clonedHeaders,
    );
    if (canonical == null) {
      return inner.send(outgoingRequest);
    }

    if (policy == PrefetchPolicy.cacheFirst ||
        policy == PrefetchPolicy.consumeOnce ||
        policy == PrefetchPolicy.cacheOnly) {
      final NpfReadResult result = await NativePrefetch.readCachedEntry(
        canonical.cacheKey,
        consumeOnce: policy == PrefetchPolicy.consumeOnce,
      );
      if (result.isHit && result.entry != null) {
        return _buildStreamedResponse(
          request: request,
          entry: result.entry!,
          statusValue: 'hit',
        );
      }
      if (policy == PrefetchPolicy.cacheOnly) {
        throw NativePrefetchCacheMissException(
          url: request.url.toString(),
          cacheKey: canonical.cacheKey,
        );
      }
      return inner.send(outgoingRequest);
    }

    // PrefetchPolicy.networkFirst
    try {
      return await inner.send(outgoingRequest);
    } on SocketException {
      return _fallbackOrRethrow(request: request, cacheKey: canonical.cacheKey);
    } on http.ClientException {
      return _fallbackOrRethrow(request: request, cacheKey: canonical.cacheKey);
    } on TimeoutException {
      return _fallbackOrRethrow(request: request, cacheKey: canonical.cacheKey);
    }
  }

  Future<http.StreamedResponse> _fallbackOrRethrow({
    required http.BaseRequest request,
    required String cacheKey,
  }) async {
    final NpfReadResult result = await NativePrefetch.readCachedEntry(cacheKey);
    if (result.isHit && result.entry != null) {
      return _buildStreamedResponse(
        request: request,
        entry: result.entry!,
        statusValue: 'fallback-hit',
      );
    }
    throw http.ClientException(
      'Network request failed and no fresh .npf cache entry was available.',
      request.url,
    );
  }

  CanonicalizedRequest? _canonicalizeRequest({
    required http.BaseRequest request,
    required Map<String, String> clonedHeaders,
  }) {
    final Map<String, String> mergedHeaders = <String, String>{
      ...NativePrefetch.defaultHeaders,
      ...clonedHeaders,
    };
    String? contentType;
    for (final MapEntry<String, String> entry in mergedHeaders.entries) {
      if (entry.key.toLowerCase() == 'content-type') {
        contentType = entry.value;
        break;
      }
    }

    Object? body;
    if (request is http.Request) {
      body = request.bodyBytes;
    }

    try {
      return RequestCanonicalizer.canonicalize(
        method: request.method,
        url: request.url.toString(),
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

  http.StreamedResponse _buildStreamedResponse({
    required http.BaseRequest request,
    required NpfEntry entry,
    required String statusValue,
  }) {
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    final Map<String, String> headers = <String, String>{
      for (final MapEntry<String, List<String>> h
          in entry.metadata.headers.entries)
        h.key: h.value.join(', '),
      NativePrefetchHeaders.statusHeader: statusValue,
      NativePrefetchHeaders.sourceHeader: entry.metadata.source,
      NativePrefetchHeaders.ageHeader: entry.metadata
          .ageSeconds(nowMs)
          .toString(),
    };

    return http.StreamedResponse(
      Stream<List<int>>.value(entry.bodyBytes),
      entry.metadata.statusCode,
      contentLength: entry.bodyBytes.length,
      request: request,
      headers: headers,
    );
  }

  http.BaseRequest _cloneRequestWithHeaders(
    http.BaseRequest original,
    Map<String, String> sanitizedHeaders,
  ) {
    if (original is http.Request) {
      final http.Request copy = http.Request(original.method, original.url)
        ..followRedirects = original.followRedirects
        ..maxRedirects = original.maxRedirects
        ..persistentConnection = original.persistentConnection
        ..bodyBytes = original.bodyBytes;
      copy.headers.addAll(sanitizedHeaders);
      return copy;
    }
    try {
      original.headers
        ..clear()
        ..addAll(sanitizedHeaders);
      return original;
    } on UnsupportedError {
      final _SanitizedBaseRequest wrapper = _SanitizedBaseRequest(
        original: original,
        sanitizedHeaders: sanitizedHeaders,
      );
      return wrapper;
    }
  }

  @override
  void close() {
    inner.close();
  }
}

class _SanitizedBaseRequest extends http.BaseRequest {
  _SanitizedBaseRequest({
    required this.original,
    required Map<String, String> sanitizedHeaders,
  }) : super(original.method, original.url) {
    followRedirects = original.followRedirects;
    maxRedirects = original.maxRedirects;
    persistentConnection = original.persistentConnection;
    headers.addAll(sanitizedHeaders);
  }

  final http.BaseRequest original;

  @override
  int? get contentLength => original.contentLength;

  @override
  http.ByteStream finalize() {
    super.finalize();
    return original.finalize();
  }
}
