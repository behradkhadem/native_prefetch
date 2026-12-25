import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:native_prefetch/native_prefetch.dart';

NpfMetadata _meta({
  required String endpointId,
  int fetchedAtMs = 1000,
  int expiresAtMs = 5000,
}) {
  return NpfMetadata(
    endpointId: endpointId,
    userScope: 'anonymous',
    method: 'GET',
    normalizedUrl: 'https://api.example.com/$endpointId',
    statusCode: 200,
    headers: const <String, List<String>>{
      'content-type': <String>['application/json'],
    },
    fetchedAtMs: fetchedAtMs,
    expiresAtMs: expiresAtMs,
    source: NativePrefetchSource.androidPush.wireValue,
  );
}

Uint8List _dek() => Uint8List.fromList(List<int>.generate(32, (int i) => i + 1));

void main() {
  late Directory tempDir;
  late NpfCacheStore store;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('npf_store_test_');
    store = NpfCacheStore(cacheDirPath: tempDir.path);
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  test('readEntry returns miss, hit, expired, missingDek, and corruptOrTampered', () async {
    expect(
      (await store.readEntry('nonexistent')).status,
      NpfReadStatus.miss,
    );

    final Uint8List dek = _dek();
    await store.writeEntryAtomicForTesting(
      cacheKey: 'k1',
      metadata: _meta(endpointId: 'feed', fetchedAtMs: 1000, expiresAtMs: 5000),
      bodyBytes: Uint8List.fromList(utf8.encode('{"items":[1,2]}')),
      dekBytes: dek,
    );

    // Hit when fresh
    final NpfReadResult hit = await store.readEntry(
      'k1',
      dekBytes: dek,
      nowMs: 2000,
    );
    expect(hit.isHit, isTrue);
    expect(utf8.decode(hit.entry!.bodyBytes), '{"items":[1,2]}');

    // Expired when nowMs >= expiresAtMs
    final NpfReadResult expired = await store.readEntry(
      'k1',
      dekBytes: dek,
      nowMs: 5000,
    );
    expect(expired.status, NpfReadStatus.expired);

    // allowExpired returns hit for fallback inspection
    final NpfReadResult allowed = await store.readEntry(
      'k1',
      dekBytes: dek,
      nowMs: 5000,
      allowExpired: true,
    );
    expect(allowed.isHit, isTrue);

    // Missing DEK
    final NpfReadResult missingDek = await store.readEntry('k1', nowMs: 2000);
    expect(missingDek.status, NpfReadStatus.missingDek);

    // Tampered file returns corruptOrTampered instead of throwing
    final File file = store.entryFile('k1');
    final Uint8List bytes = Uint8List.fromList(file.readAsBytesSync());
    bytes[bytes.length - 1] ^= 0xFF;
    file.writeAsBytesSync(bytes, flush: true);

    final NpfReadResult corrupt = await store.readEntry(
      'k1',
      dekBytes: dek,
      nowMs: 2000,
    );
    expect(corrupt.status, NpfReadStatus.corruptOrTampered);
  });

  test('consumeOnce returns hit once and immediately deletes entry and tag', () async {
    await store.writeEntryAtomicForTesting(
      cacheKey: 'once_key',
      metadata: _meta(endpointId: 'inbox', expiresAtMs: 9000),
      bodyBytes: Uint8List.fromList(utf8.encode('{"unread":3}')),
    );

    expect(store.entryFile('once_key').existsSync(), isTrue);
    expect(store.tagFile('inbox', 'once_key').existsSync(), isTrue);

    final NpfReadResult first = await store.consumeOnce(
      'once_key',
      nowMs: 2000,
    );
    expect(first.isHit, isTrue);
    expect(utf8.decode(first.entry!.bodyBytes), '{"unread":3}');
    expect(store.entryFile('once_key').existsSync(), isFalse);
    expect(store.tagFile('inbox', 'once_key').existsSync(), isFalse);

    final NpfReadResult second = await store.consumeOnce(
      'once_key',
      nowMs: 2000,
    );
    expect(second.status, NpfReadStatus.miss);
  });

  test('invalidateEndpoint removes only tagged entries in O(k) without touching others', () async {
    await store.writeEntryAtomicForTesting(
      cacheKey: 'chat_1',
      metadata: _meta(endpointId: 'chat_thread', expiresAtMs: 9000),
      bodyBytes: Uint8List.fromList(utf8.encode('1')),
    );
    await store.writeEntryAtomicForTesting(
      cacheKey: 'chat_2',
      metadata: _meta(endpointId: 'chat_thread', expiresAtMs: 9000),
      bodyBytes: Uint8List.fromList(utf8.encode('2')),
    );
    await store.writeEntryAtomicForTesting(
      cacheKey: 'profile_1',
      metadata: _meta(endpointId: 'user_profile', expiresAtMs: 9000),
      bodyBytes: Uint8List.fromList(utf8.encode('3')),
    );

    final int invalidated = await store.invalidateEndpoint('chat_thread');
    expect(invalidated, 2);
    expect(store.entryFile('chat_1').existsSync(), isFalse);
    expect(store.entryFile('chat_2').existsSync(), isFalse);
    expect(store.tagFile('chat_thread', 'chat_1').existsSync(), isFalse);
    expect(store.tagFile('chat_thread', 'chat_2').existsSync(), isFalse);

    // Unrelated endpoint remains completely intact.
    expect(store.entryFile('profile_1').existsSync(), isTrue);
    expect(store.tagFile('user_profile', 'profile_1').existsSync(), isTrue);
  });
}
