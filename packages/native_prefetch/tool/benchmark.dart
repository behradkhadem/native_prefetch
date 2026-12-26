import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:native_prefetch/src/cache/canonicalizer.dart';
import 'package:native_prefetch/src/cache/npf_codec.dart';
import 'package:native_prefetch/src/cache/npf_models.dart';
import 'package:native_prefetch/src/cache/npf_store.dart';

/// Local benchmark suite for `native_prefetch` core operations:
/// - `RequestCanonicalizer` (URL + RFC 8785 JCS)
/// - `NpfCacheStore.readValidEntry()` (1 KB plain, 1 KB / 10 KB / 100 KB AES-256-GCM)
/// - `NpfCacheStore.invalidateEndpoint()` (O(k) tag invalidation)
Future<void> main() async {
  stdout.writeln('=== native_prefetch Local Benchmark Suite (v1.0.0) ===');
  stdout.writeln('Platform: ${Platform.operatingSystem} (${Platform.version})');
  stdout.writeln('');

  final Directory tempDir = Directory.systemTemp.createTempSync('npf_bench_');
  try {
    await _benchCanonicalizer();
    await _benchCacheReads(tempDir);
    await _benchTagInvalidation(tempDir);
  } finally {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  }
}

Future<void> _benchCanonicalizer() async {
  const int iterations = 5000;
  final Stopwatch sw = Stopwatch()..start();
  for (int i = 0; i < iterations; i++) {
    RequestCanonicalizer.canonicalize(
      method: 'POST',
      url: 'https://API.Example.com:443/v1/feed//items/?z=9&a=1&b=hello%20world#frag',
      body: <String, Object?>{
        'b': 1.0,
        'a': 'value/$i',
        'nested': <String, Object?>{'z': true, 'a': -0.0},
      },
      contentType: 'application/json; charset=utf-8',
      varyHeaders: const <String>['Accept-Language', 'X-Theme'],
      requestHeaders: const <String, String>{
        'accept-language': 'en-US, en;q=0.9',
        'x-theme': 'dark',
      },
      userId: 'user-12345',
    );
  }
  sw.stop();
  final double avgUs = sw.elapsedMicroseconds / iterations;
  stdout.writeln(
    'Canonicalizer (URL + JCS + Vary + SHA-256, $iterations iters): '
    '${avgUs.toStringAsFixed(2)} us/op',
  );
}

Future<void> _benchCacheReads(Directory tempDir) async {
  final NpfCacheStore store = NpfCacheStore(cacheDirPath: tempDir.path);
  final Directory entriesDir = Directory('${tempDir.path}/entries')
    ..createSync(recursive: true);
  final Uint8List dek = Uint8List.fromList(
    List<int>.generate(32, (int i) => (i * 11 + 5) & 0xff),
  );

  Future<void> runCase({
    required String label,
    required int bodySize,
    required bool encrypted,
    required int iterations,
  }) async {
    final String key = RequestCanonicalizer.canonicalize(
      method: 'GET',
      url: 'https://api.example.com/bench/$label',
    ).cacheKey;
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    final Uint8List bodyBytes = Uint8List.fromList(
      utf8.encode(
        jsonEncode(<String, Object?>{
          'label': label,
          'data': 'a' * bodySize,
        }),
      ),
    );
    final Uint8List encoded = await NpfCodec.encode(
      metadata: NpfMetadata(
        endpointId: 'bench',
        userScope: 'anonymous',
        method: 'GET',
        normalizedUrl: 'https://api.example.com/bench/$label',
        statusCode: 200,
        headers: const <String, List<String>>{
          'content-type': <String>['application/json'],
        },
        fetchedAtMs: nowMs,
        expiresAtMs: nowMs + 3600000,
        source: 'benchmark',
      ),
      bodyBytes: bodyBytes,
      dekBytes: encrypted ? dek : null,
    );
    File('${entriesDir.path}/$key.npf').writeAsBytesSync(encoded, flush: true);

    // Warmup
    await store.readEntry(key, dekBytes: encrypted ? dek : null);

    final List<int> latenciesUs = <int>[];
    for (int i = 0; i < iterations; i++) {
      final Stopwatch sw = Stopwatch()..start();
      final NpfReadResult result = await store.readEntry(
        key,
        dekBytes: encrypted ? dek : null,
      );
      sw.stop();
      if (!result.isHit || result.entry == null) {
        throw StateError('Benchmark entry unexpectedly missed: $label');
      }
      latenciesUs.add(sw.elapsedMicroseconds);
    }
    latenciesUs.sort();
    final double meanMs =
        latenciesUs.reduce((int a, int b) => a + b) / iterations / 1000.0;
    final double p50Ms = latenciesUs[iterations ~/ 2] / 1000.0;
    final double p95Ms = latenciesUs[(iterations * 0.95).floor()] / 1000.0;

    stdout.writeln(
      'Read [$label] ($iterations iters): '
      'mean=${meanMs.toStringAsFixed(3)} ms, '
      'p50=${p50Ms.toStringAsFixed(3)} ms, '
      'p95=${p95Ms.toStringAsFixed(3)} ms',
    );
  }

  await runCase(
    label: '1KB_plain',
    bodySize: 1024,
    encrypted: false,
    iterations: 500,
  );
  await runCase(
    label: '1KB_aes_gcm',
    bodySize: 1024,
    encrypted: true,
    iterations: 500,
  );
  await runCase(
    label: '10KB_aes_gcm',
    bodySize: 10 * 1024,
    encrypted: true,
    iterations: 300,
  );
  await runCase(
    label: '100KB_aes_gcm_isolate',
    bodySize: 100 * 1024,
    encrypted: true,
    iterations: 100,
  );
}

Future<void> _benchTagInvalidation(Directory tempDir) async {
  final NpfCacheStore store = NpfCacheStore(cacheDirPath: tempDir.path);
  final Directory entriesDir = Directory('${tempDir.path}/entries')
    ..createSync(recursive: true);
  final Directory tagsDir = Directory('${tempDir.path}/tags/target_ep')
    ..createSync(recursive: true);

  // Create 500 unrelated entries + 25 target entries.
  for (int i = 0; i < 500; i++) {
    File('${entriesDir.path}/other_$i.npf').writeAsBytesSync(const <int>[1, 2]);
  }
  for (int i = 0; i < 25; i++) {
    final String key = 'target_$i';
    File('${entriesDir.path}/$key.npf').writeAsBytesSync(const <int>[1, 2]);
    File('${tagsDir.path}/$key').writeAsBytesSync(const <int>[]);
  }

  final Stopwatch sw = Stopwatch()..start();
  await store.invalidateEndpoint('target_ep');
  sw.stop();
  stdout.writeln(
    'O(k) Tag Invalidation (k=25 out of 525 total entries): '
    '${(sw.elapsedMicroseconds / 1000.0).toStringAsFixed(3)} ms',
  );
}
