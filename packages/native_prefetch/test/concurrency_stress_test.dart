import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:native_prefetch/native_prefetch.dart';

void main() {
  test(
    '2,000-iteration concurrent atomic write, read, consumeOnce & O(k) '
    'invalidation stress test produces zero corrupt reads',
    () async {
      final Directory tempDir =
          Directory.systemTemp.createTempSync('npf_stress_2000_');
      addTearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      final NpfCacheStore store = NpfCacheStore(cacheDirPath: tempDir.path);
      final Directory entriesDir = Directory('${tempDir.path}/entries')
        ..createSync(recursive: true);
      final Directory tagsDir = Directory('${tempDir.path}/tags')
        ..createSync(recursive: true);

      final Uint8List dek = Uint8List.fromList(
        List<int>.generate(32, (int i) => (i * 17 + 3) & 0xff),
      );
      final Random rng = Random(42);
      const List<String> endpoints = <String>['feed', 'thread', 'profile'];
      final List<String> keys = List<String>.generate(
        12,
        (int i) => RequestCanonicalizer.canonicalize(
          method: 'GET',
          url: 'https://api.example.com/v1/items/$i',
        ).cacheKey,
      );

      int successfulReads = 0;
      int successfulWrites = 0;
      int corruptOrTamperedReads = 0;

      Future<void> atomicWrite({
        required String key,
        required String endpointId,
        required int iteration,
        required bool encrypted,
        required bool largePayload,
      }) async {
        final int nowMs = DateTime.now().millisecondsSinceEpoch;
        final String bodyString = largePayload
            ? jsonEncode(<String, Object?>{
                'iter': iteration,
                'endpoint': endpointId,
                'pad': 'x' * 55000,
              })
            : jsonEncode(<String, Object?>{
                'iter': iteration,
                'endpoint': endpointId,
              });
        final Uint8List bodyBytes = Uint8List.fromList(utf8.encode(bodyString));
        final NpfMetadata metadata = NpfMetadata(
          endpointId: endpointId,
          userScope: 'anonymous',
          method: 'GET',
          normalizedUrl: 'https://api.example.com/v1/items/$key',
          statusCode: 200,
          headers: const <String, List<String>>{
            'content-type': <String>['application/json'],
          },
          fetchedAtMs: nowMs,
          expiresAtMs: nowMs + 600000,
          source: 'stress_writer',
        );

        final Uint8List encoded = await NpfCodec.encode(
          metadata: metadata,
          bodyBytes: bodyBytes,
          dekBytes: encrypted ? dek : null,
        );

        // 1. Tag-first write.
        final Directory epTagDir = Directory('${tagsDir.path}/$endpointId');
        if (!epTagDir.existsSync()) {
          epTagDir.createSync(recursive: true);
        }
        final File tagFile = File('${epTagDir.path}/$key');
        tagFile.writeAsBytesSync(const <int>[]);

        // 2. Write temp file and atomically rename.
        final File tmpFile = File(
          '${entriesDir.path}/$key.npf.tmp.$pid.$iteration',
        );
        final File targetFile = File('${entriesDir.path}/$key.npf');
        tmpFile.writeAsBytesSync(encoded, flush: true);

        for (int attempt = 0; attempt < 5; attempt++) {
          try {
            tmpFile.renameSync(targetFile.path);
            successfulWrites++;
            return;
          } on FileSystemException {
            // Windows NTFS may briefly lock targetFile while a reader has it
            // open; retry briefly before cleaning up temp file.
            await Future<void>.delayed(const Duration(milliseconds: 1));
          }
        }
        if (tmpFile.existsSync()) {
          tmpFile.deleteSync();
        }
      }

      // Seed initial entries so readers hit immediately.
      for (int i = 0; i < keys.length; i++) {
        await atomicWrite(
          key: keys[i],
          endpointId: endpoints[i % endpoints.length],
          iteration: i,
          encrypted: i.isEven,
          largePayload: i == 0,
        );
      }

      const int totalIterations = 2000;
      const int batchSize = 20;

      for (int batchStart = 0;
          batchStart < totalIterations;
          batchStart += batchSize) {
        final List<Future<void>> ops = <Future<void>>[];
        for (int offset = 0; offset < batchSize; offset++) {
          final int iter = batchStart + offset;
          final int keyIdx = iter % keys.length;
          final String key = keys[keyIdx];
          final String endpointId = endpoints[keyIdx % endpoints.length];
          final int action = iter % 10;

          if (action < 4) {
            // Writer (unencrypted, encrypted, or > 50 KB isolate-offloaded).
            ops.add(
              atomicWrite(
                key: key,
                endpointId: endpointId,
                iteration: iter,
                encrypted: iter.isEven,
                largePayload: iter % 100 == 0,
              ),
            );
          } else if (action < 8) {
            // Foreground readEntry (strictly read-only).
            ops.add(() async {
              final NpfReadResult result = await store.readEntry(
                key,
                dekBytes: dek,
              );
              if (result.status == NpfReadStatus.corruptOrTampered) {
                corruptOrTamperedReads++;
              } else if (result.isHit && result.entry != null) {
                final NpfEntry entry = result.entry!;
                final Map<String, dynamic> decoded =
                    jsonDecode(utf8.decode(entry.bodyBytes))
                        as Map<String, dynamic>;
                if (decoded['endpoint'] != entry.metadata.endpointId) {
                  corruptOrTamperedReads++;
                }
                successfulReads++;
              }
            }());
          } else if (action == 8) {
            // Foreground consumeOnce read.
            ops.add(() async {
              final NpfReadResult result = await store.consumeOnce(
                key,
                dekBytes: dek,
              );
              if (result.status == NpfReadStatus.corruptOrTampered) {
                corruptOrTamperedReads++;
              } else if (result.isHit && result.entry != null) {
                final NpfEntry entry = result.entry!;
                final Map<String, dynamic> decoded =
                    jsonDecode(utf8.decode(entry.bodyBytes))
                        as Map<String, dynamic>;
                if (decoded['endpoint'] != entry.metadata.endpointId) {
                  corruptOrTamperedReads++;
                }
                successfulReads++;
              }
            }());
          } else {
            // O(k) tag invalidation or summary listing.
            if (rng.nextBool()) {
              ops.add(store.invalidateEndpoint(endpointId));
            } else {
              ops.add(
                store.listEntrySummaries().then((_) {}),
              );
            }
          }
        }
        await Future.wait<void>(ops);
      }

      // Verify zero corrupt reads, meaningful throughput, and zero leaked .tmp files.
      expect(corruptOrTamperedReads, 0);
      expect(successfulWrites, greaterThan(0));
      expect(successfulReads, greaterThan(0));

      final List<FileSystemEntity> leftoverTemps = entriesDir
          .listSync()
          .where((FileSystemEntity e) => e.path.contains('.tmp.'))
          .toList();
      expect(leftoverTemps, isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
