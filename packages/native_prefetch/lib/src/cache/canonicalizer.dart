/// Deterministic request canonicalizer and SHA-256 cache key generator.
///
/// Implements `docs/SPEC.md` §5.1 identically across Dart, Swift, and Kotlin.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:meta/meta.dart';

import 'jcs.dart';

/// Complete breakdown of a canonicalized HTTP request and its `.npf` cache key.
@immutable
class CanonicalizedRequest {
  const CanonicalizedRequest({
    required this.method,
    required this.normalizedUrl,
    required this.bodySha256,
    required this.varyString,
    required this.userScope,
    required this.canonicalString,
    required this.cacheKey,
    this.jcsCanonicalBody,
    this.missingVaryHeaders = const <String>[],
  });

  final String method;
  final String normalizedUrl;
  final String bodySha256;
  final String varyString;
  final String userScope;
  final String canonicalString;
  final String cacheKey;

  /// Canonical RFC 8785 JCS string when the request is a JSON `POST`.
  final String? jcsCanonicalBody;

  /// Configured `varyHeaders` that were absent from outgoing request headers.
  final List<String> missingVaryHeaders;
}

/// Deterministic URL, RFC 8785 JCS body, `Vary`, and user-scope canonicalizer.
abstract final class RequestCanonicalizer {
  static final RegExp _whitespaceRuns = RegExp(r'[ \t\r\n]+');
  static const String _hexUpper = '0123456789ABCDEF';

  /// Computes the persisted `userScope` value (`"anonymous"` or SHA-256 hex).
  static String hashUserScope(String? userId) {
    if (userId == null || userId.isEmpty) {
      return 'anonymous';
    }
    return sha256.convert(utf8.encode(userId)).toString();
  }

  /// Returns `true` if [contentType] denotes a JSON media type
  /// (`application/json` or any `*/...+json`, ignoring `; charset=...`).
  static bool isJsonContentType(String? contentType) {
    if (contentType == null || contentType.isEmpty) {
      return false;
    }
    final int semicolon = contentType.indexOf(';');
    final String essence =
        (semicolon == -1 ? contentType : contentType.substring(0, semicolon))
            .trim()
            .toLowerCase();
    return essence == 'application/json' || essence.endsWith('+json');
  }

  /// Canonicalizes an HTTP request per `docs/SPEC.md` §5.1.
  ///
  /// [body] may be `null`, a `String`, raw `Uint8List`/`List<int>`, or a
  /// JSON-serializable `Map`/`List` (when [contentType] is JSON).
  ///
  /// If [prehashedUserScope] is provided (e.g. `NativePrefetch.userScope`), it
  /// is used directly without re-hashing [userId].
  static CanonicalizedRequest canonicalize({
    required String method,
    required String url,
    Object? body,
    String? contentType,
    List<String> varyHeaders = const <String>[],
    Map<String, String> requestHeaders = const <String, String>{},
    String? userId,
    String? prehashedUserScope,
  }) {
    final String normMethod = method.trim().toUpperCase();
    final String normalizedUrl = normalizeUrl(url);

    String bodySha256 = '';
    String? jcsCanonicalBody;
    if (normMethod != 'GET' && normMethod != 'HEAD' && body != null) {
      if (isJsonContentType(contentType)) {
        final String jcs = _canonicalizeJsonBody(body);
        if (jcs.isNotEmpty) {
          jcsCanonicalBody = jcs;
          bodySha256 = sha256.convert(utf8.encode(jcs)).toString();
        }
      } else {
        final List<int> rawBytes = _extractRawBytes(body);
        if (rawBytes.isNotEmpty) {
          bodySha256 = sha256.convert(rawBytes).toString();
        }
      }
    }

    final ({String varyString, List<String> missing}) varyResult =
        _canonicalizeVaryHeaders(varyHeaders, requestHeaders);
    final String userScope =
        prehashedUserScope != null && prehashedUserScope.isNotEmpty
            ? prehashedUserScope
            : hashUserScope(userId);
    final String canonicalString =
        '$normMethod|$normalizedUrl|$bodySha256|${varyResult.varyString}|$userScope';
    final String cacheKey = sha256
        .convert(utf8.encode(canonicalString))
        .toString();

    return CanonicalizedRequest(
      method: normMethod,
      normalizedUrl: normalizedUrl,
      bodySha256: bodySha256,
      varyString: varyResult.varyString,
      userScope: userScope,
      canonicalString: canonicalString,
      cacheKey: cacheKey,
      jcsCanonicalBody: jcsCanonicalBody,
      missingVaryHeaders: varyResult.missing,
    );
  }

  /// Normalizes a URL per `docs/SPEC.md` §5.1 steps 2–6.
  static String normalizeUrl(String rawUrl) {
    // Step 6: strip fragment.
    final int hashIndex = rawUrl.indexOf('#');
    final String withoutFragment = hashIndex == -1
        ? rawUrl
        : rawUrl.substring(0, hashIndex);

    // Split query string.
    final int queryIndex = withoutFragment.indexOf('?');
    final String beforeQuery = queryIndex == -1
        ? withoutFragment
        : withoutFragment.substring(0, queryIndex);
    final String? rawQuery = queryIndex == -1
        ? null
        : withoutFragment.substring(queryIndex + 1);

    // Extract scheme.
    final int schemeSep = beforeQuery.indexOf('://');
    if (schemeSep <= 0) {
      throw FormatException('URL must include a scheme (e.g., https://): $rawUrl');
    }
    final String scheme = beforeQuery.substring(0, schemeSep).toLowerCase();
    final String afterScheme = beforeQuery.substring(schemeSep + 3);

    // Split authority and path.
    final int pathStart = afterScheme.indexOf('/');
    final String rawAuthority = pathStart == -1
        ? afterScheme
        : afterScheme.substring(0, pathStart);
    final String rawPath = pathStart == -1
        ? ''
        : afterScheme.substring(pathStart);

    // Step 2 & 3: lowercase host, strip default ports (:443 for https, :80 for http).
    final String normalizedAuthority = _normalizeAuthority(scheme, rawAuthority);

    // Step 4: RFC 3986 §5.2.4 path normalization.
    final String normalizedPath = _normalizePath(rawPath);

    // Step 5: UTF-8 byte-order query canonicalization.
    final String normalizedQuery = _normalizeQuery(rawQuery);

    if (normalizedQuery.isEmpty) {
      return '$scheme://$normalizedAuthority$normalizedPath';
    }
    return '$scheme://$normalizedAuthority$normalizedPath?$normalizedQuery';
  }

  static String _normalizeAuthority(String scheme, String authority) {
    String host;
    String? port;

    if (authority.startsWith('[')) {
      // IPv6 literal, e.g. [::1]:8080
      final int closeBracket = authority.indexOf(']');
      if (closeBracket == -1) {
        throw FormatException('Invalid IPv6 host in authority: $authority');
      }
      host = authority.substring(0, closeBracket + 1).toLowerCase();
      if (closeBracket + 1 < authority.length &&
          authority[closeBracket + 1] == ':') {
        port = authority.substring(closeBracket + 2);
      }
    } else {
      final int colonIndex = authority.lastIndexOf(':');
      if (colonIndex != -1) {
        host = authority.substring(0, colonIndex).toLowerCase();
        port = authority.substring(colonIndex + 1);
      } else {
        host = authority.toLowerCase();
      }
    }

    if (port == null ||
        port.isEmpty ||
        (scheme == 'https' && port == '443') ||
        (scheme == 'http' && port == '80')) {
      return host;
    }
    return '$host:$port';
  }

  static String _normalizePath(String rawPath) {
    if (rawPath.isEmpty || rawPath == '/') {
      return '/';
    }
    final List<String> segments = rawPath.split('/');
    final List<String> stack = <String>[];
    for (final String segment in segments) {
      if (segment.isEmpty || segment == '.') {
        continue;
      }
      if (segment == '..') {
        if (stack.isNotEmpty) {
          stack.removeLast();
        }
        continue;
      }
      stack.add(segment);
    }
    if (stack.isEmpty) {
      return '/';
    }
    return '/${stack.join('/')}';
  }

  static String _normalizeQuery(String? rawQuery) {
    if (rawQuery == null || rawQuery.isEmpty) {
      return '';
    }
    final List<_QueryPair> pairs = <_QueryPair>[];
    for (final String part in rawQuery.split('&')) {
      if (part.isEmpty) {
        continue;
      }
      final int eqIndex = part.indexOf('=');
      final String rawKey = eqIndex == -1 ? part : part.substring(0, eqIndex);
      final String rawValue = eqIndex == -1 ? '' : part.substring(eqIndex + 1);

      final Uint8List decodedKeyBytes = _percentDecodeToBytes(rawKey);
      final Uint8List decodedValueBytes = _percentDecodeToBytes(rawValue);

      final String encodedKey = _rfc3986PercentEncode(decodedKeyBytes);
      final String encodedValue = _rfc3986PercentEncode(decodedValueBytes);

      pairs.add(
        _QueryPair(
          encodedKey: encodedKey,
          encodedValue: encodedValue,
          keyUtf8: Uint8List.fromList(utf8.encode(encodedKey)),
          valueUtf8: Uint8List.fromList(utf8.encode(encodedValue)),
        ),
      );
    }

    pairs.sort((_QueryPair a, _QueryPair b) {
      final int keyCmp = _compareUnsignedBytes(a.keyUtf8, b.keyUtf8);
      if (keyCmp != 0) {
        return keyCmp;
      }
      return _compareUnsignedBytes(a.valueUtf8, b.valueUtf8);
    });

    return pairs
        .map((_QueryPair p) => '${p.encodedKey}=${p.encodedValue}')
        .join('&');
  }

  /// Percent-decodes [input] into raw UTF-8 bytes without turning `+` into space.
  static Uint8List _percentDecodeToBytes(String input) {
    final BytesBuilder builder = BytesBuilder(copy: false);
    int i = 0;
    while (i < input.length) {
      final int unit = input.codeUnitAt(i);
      if (unit == 0x25 /* % */ && i + 2 < input.length) {
        final int hi = _hexValue(input.codeUnitAt(i + 1));
        final int lo = _hexValue(input.codeUnitAt(i + 2));
        if (hi != -1 && lo != -1) {
          builder.addByte((hi << 4) | lo);
          i += 3;
          continue;
        }
      }
      // Handle full Unicode scalar value (including surrogate pairs).
      if (unit >= 0xD800 && unit <= 0xDBFF && i + 1 < input.length) {
        final int low = input.codeUnitAt(i + 1);
        if (low >= 0xDC00 && low <= 0xDFFF) {
          builder.add(utf8.encode(input.substring(i, i + 2)));
          i += 2;
          continue;
        }
      }
      if (unit < 0x80) {
        builder.addByte(unit);
      } else {
        builder.add(utf8.encode(String.fromCharCode(unit)));
      }
      i += 1;
    }
    return builder.takeBytes();
  }

  /// Percent-encodes [bytes] strictly per RFC 3986 unreserved characters
  /// (`A-Z a-z 0-9 - . _ ~`) using uppercase hex escapes (`%XX`).
  static String _rfc3986PercentEncode(Uint8List bytes) {
    final StringBuffer buffer = StringBuffer();
    for (int i = 0; i < bytes.length; i++) {
      final int b = bytes[i];
      if (_isRfc3986Unreserved(b)) {
        buffer.writeCharCode(b);
      } else {
        buffer.write('%');
        buffer.write(_hexUpper[(b >> 4) & 0x0F]);
        buffer.write(_hexUpper[b & 0x0F]);
      }
    }
    return buffer.toString();
  }

  static bool _isRfc3986Unreserved(int b) {
    return (b >= 0x41 && b <= 0x5A) || // A-Z
        (b >= 0x61 && b <= 0x7A) || // a-z
        (b >= 0x30 && b <= 0x39) || // 0-9
        b == 0x2D || // -
        b == 0x2E || // .
        b == 0x5F || // _
        b == 0x7E; // ~
  }

  static int _hexValue(int codeUnit) {
    if (codeUnit >= 0x30 && codeUnit <= 0x39) {
      return codeUnit - 0x30;
    }
    if (codeUnit >= 0x41 && codeUnit <= 0x46) {
      return codeUnit - 0x41 + 10;
    }
    if (codeUnit >= 0x61 && codeUnit <= 0x66) {
      return codeUnit - 0x61 + 10;
    }
    return -1;
  }

  static int _compareUnsignedBytes(Uint8List a, Uint8List b) {
    final int minLen = a.length < b.length ? a.length : b.length;
    for (int i = 0; i < minLen; i++) {
      final int diff = (a[i] & 0xFF) - (b[i] & 0xFF);
      if (diff != 0) {
        return diff;
      }
    }
    return a.length - b.length;
  }

  static String _canonicalizeJsonBody(Object body) {
    if (body is String) {
      if (body.isEmpty) {
        return '';
      }
      return JcsSerializer.canonicalizeJsonString(body);
    }
    if (body is Uint8List) {
      if (body.isEmpty) {
        return '';
      }
      return JcsSerializer.canonicalizeJsonString(utf8.decode(body));
    }
    if (body is List<int>) {
      if (body.isEmpty) {
        return '';
      }
      return JcsSerializer.canonicalizeJsonString(utf8.decode(body));
    }
    return JcsSerializer.canonicalize(body);
  }

  static List<int> _extractRawBytes(Object body) {
    if (body is Uint8List) {
      return body;
    }
    if (body is List<int>) {
      return body;
    }
    if (body is String) {
      return utf8.encode(body);
    }
    return utf8.encode(body.toString());
  }

  static ({String varyString, List<String> missing}) _canonicalizeVaryHeaders(
    List<String> varyHeaders,
    Map<String, String> requestHeaders,
  ) {
    if (varyHeaders.isEmpty) {
      return (varyString: '', missing: const <String>[]);
    }

    final Map<String, String> lowerHeaders = <String, String>{};
    for (final MapEntry<String, String> entry in requestHeaders.entries) {
      lowerHeaders[entry.key.trim().toLowerCase()] = entry.value;
    }

    final List<String> sortedNames = varyHeaders
        .map((String h) => h.trim().toLowerCase())
        .toSet()
        .toList()
      ..sort();

    final List<String> parts = <String>[];
    final List<String> missing = <String>[];
    for (final String name in sortedNames) {
      final String? rawValue = lowerHeaders[name];
      if (rawValue == null) {
        missing.add(name);
        parts.add('$name=');
      } else {
        final String normalized = rawValue.trim().replaceAll(
          _whitespaceRuns,
          ' ',
        );
        parts.add('$name=$normalized');
      }
    }
    return (varyString: parts.join(';'), missing: missing);
  }
}

class _QueryPair {
  const _QueryPair({
    required this.encodedKey,
    required this.encodedValue,
    required this.keyUtf8,
    required this.valueUtf8,
  });

  final String encodedKey;
  final String encodedValue;
  final Uint8List keyUtf8;
  final Uint8List valueUtf8;
}
