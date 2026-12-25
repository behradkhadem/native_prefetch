import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:native_prefetch/native_prefetch.dart';

File _locateVectorsFile() {
  final List<String> candidates = <String>[
    'spec/canonicalization_vectors.json',
    '../../spec/canonicalization_vectors.json',
  ];
  for (final String candidate in candidates) {
    final File file = File(candidate);
    if (file.existsSync()) {
      return file;
    }
  }
  throw StateError(
    'Could not locate spec/canonicalization_vectors.json from ${Directory.current.path}',
  );
}

void main() {
  final File vectorsFile = _locateVectorsFile();
  final Map<String, Object?> document =
      (jsonDecode(vectorsFile.readAsStringSync()) as Map<Object?, Object?>)
          .cast<String, Object?>();
  final List<Object?> rawVectors = document['vectors']! as List<Object?>;
  final List<Object?> invalidJcsInputs =
      document['invalid_jcs_json_inputs']! as List<Object?>;

  test('conformance suite contains at least 80 golden vectors', () {
    expect(rawVectors.length, greaterThanOrEqualTo(80));
    expect(document['vector_count'], rawVectors.length);
  });

  group('Shared spec/canonicalization_vectors.json parity', () {
    for (final Object? raw in rawVectors) {
      final Map<String, Object?> vector = (raw! as Map<Object?, Object?>)
          .cast<String, Object?>();
      final String id = vector['id']! as String;
      final String category = vector['category']! as String;
      final Map<String, Object?> input =
          (vector['input']! as Map<Object?, Object?>).cast<String, Object?>();
      final Map<String, Object?> expected =
          (vector['expected']! as Map<Object?, Object?>)
              .cast<String, Object?>();

      test('[$category] $id', () {
        final List<String> varyHeaders =
            (input['varyHeaders']! as List<Object?>).cast<String>();
        final Map<String, String> requestHeaders =
            (input['requestHeaders']! as Map<Object?, Object?>)
                .cast<String, String>();

        final CanonicalizedRequest actual = RequestCanonicalizer.canonicalize(
          method: input['method']! as String,
          url: input['url']! as String,
          body: input['body'],
          contentType: input['contentType'] as String?,
          varyHeaders: varyHeaders,
          requestHeaders: requestHeaders,
          userId: input['userId'] as String?,
        );

        expect(actual.method, expected['method']);
        expect(actual.normalizedUrl, expected['normalizedUrl']);
        if (expected.containsKey('jcsCanonicalBody')) {
          expect(actual.jcsCanonicalBody, expected['jcsCanonicalBody']);
        }
        expect(actual.bodySha256, expected['bodySha256']);
        expect(actual.varyString, expected['varyString']);
        expect(actual.userScope, expected['userScope']);
        expect(actual.canonicalString, expected['canonicalString']);
        expect(actual.cacheKey, expected['cacheKey']);
      });
    }
  });

  group('RFC 8785 JCS error handling & edge cases', () {
    for (final Object? rawInvalid in invalidJcsInputs) {
      final String input = rawInvalid! as String;
      test('rejects invalid JSON input: "$input"', () {
        expect(
          () => JcsSerializer.canonicalizeJsonString(input),
          throwsA(isA<JcsFormatException>()),
        );
      });
    }

    test('rejects NaN, Infinity, and -Infinity in Dart values', () {
      expect(
        () => JcsSerializer.canonicalize(<String, Object?>{'x': double.nan}),
        throwsA(isA<JcsFormatException>()),
      );
      expect(
        () => JcsSerializer.canonicalize(<String, Object?>{
          'x': double.infinity,
        }),
        throwsA(isA<JcsFormatException>()),
      );
      expect(
        () => JcsSerializer.canonicalize(<String, Object?>{
          'x': double.negativeInfinity,
        }),
        throwsA(isA<JcsFormatException>()),
      );
    });

    test('tracks missing varyHeaders for warn_missing_vary_header diagnostic', () {
      final CanonicalizedRequest res = RequestCanonicalizer.canonicalize(
        method: 'GET',
        url: 'https://api.example.com/feed',
        varyHeaders: const <String>['Accept-Language', 'X-Tenant-Id'],
        requestHeaders: const <String, String>{'Accept-Language': 'en-US'},
      );
      expect(res.missingVaryHeaders, const <String>['x-tenant-id']);
      expect(res.varyString, 'accept-language=en-US;x-tenant-id=');
    });
  });
}
