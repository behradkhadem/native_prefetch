import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:native_prefetch/native_prefetch.dart';

NpfMetadata _sampleMetadata({int expiresAtMs = 2000000000000}) {
  return NpfMetadata(
    endpointId: 'chat_thread',
    userScope: 'a94a8fe5ccb19ba61c4c0873d391e987982fbbd3',
    method: 'GET',
    normalizedUrl: 'https://api.example.com/v1/threads/42/messages',
    statusCode: 200,
    headers: const <String, List<String>>{
      'content-type': <String>['application/json; charset=utf-8'],
      'x-custom': <String>['v1', 'v2'],
    },
    etag: '"w/abc123"',
    lastModified: 'Mon, 21 Dec 2026 07:30:00 GMT',
    fetchedAtMs: 1797838200000,
    expiresAtMs: expiresAtMs,
    source: NativePrefetchSource.iosNse.wireValue,
  );
}

Uint8List _testDek([int seed = 1]) {
  return Uint8List.fromList(
    List<int>.generate(32, (int i) => (i * 7 + seed) & 0xFF),
  );
}

void main() {
  group('NpfCodec round-trip (unencrypted & encrypted)', () {
    test('unencrypted NPF1 round-trip preserves metadata and body', () async {
      final Uint8List body = Uint8List.fromList(
        utf8.encode('{"messages":[{"id":1,"text":"hello"}]}'),
      );
      final Uint8List encoded = await NpfCodec.encode(
        metadata: _sampleMetadata(),
        bodyBytes: body,
      );

      // Verify wire header: magic "NPF1", flags=0x0000, reserved=0x0000.
      expect(encoded.sublist(0, 4), NpfFormat.magicBytes);
      final ByteData header = ByteData.sublistView(encoded, 0, 12);
      expect(header.getUint16(4, Endian.big), 0x0000);
      expect(header.getUint16(6, Endian.big), 0x0000);

      final NpfEntry decoded = await NpfCodec.decode(
        encoded,
        cacheKey: 'abc123',
      );
      expect(decoded.isEncrypted, isFalse);
      expect(decoded.cacheKey, 'abc123');
      expect(decoded.metadata.endpointId, 'chat_thread');
      expect(decoded.metadata.statusCode, 200);
      expect(decoded.metadata.headers['x-custom'], <String>['v1', 'v2']);
      expect(decoded.bodyBytes, body);
    });

    test('AES-256-GCM encrypted NPF1 round-trip (small payload < 50 KB)', () async {
      final Uint8List dek = _testDek();
      final Uint8List body = Uint8List.fromList(
        utf8.encode('{"secret":"payload","count":42}'),
      );
      final Uint8List encoded = await NpfCodec.encode(
        metadata: _sampleMetadata(),
        bodyBytes: body,
        dekBytes: dek,
      );

      final ByteData header = ByteData.sublistView(encoded, 0, 12);
      expect(
        header.getUint16(4, Endian.big),
        NpfFormat.flagBodyEncryptedAes256Gcm,
      );

      final NpfEntry decoded = await NpfCodec.decode(encoded, dekBytes: dek);
      expect(decoded.isEncrypted, isTrue);
      expect(decoded.bodyBytes, body);
    });

    test('AES-256-GCM encrypted NPF1 round-trip (> 50 KB Isolate.run offload)', () async {
      final Uint8List dek = _testDek(9);
      // Create a ~120 KB valid JSON payload (> 51,200 bytes threshold).
      final List<Map<String, Object?>> items = List<Map<String, Object?>>.generate(
        1500,
        (int i) => <String, Object?>{
          'id': i,
          'title': 'Message payload item #$i with padding text for isolate offload',
        },
      );
      final Uint8List body = Uint8List.fromList(
        utf8.encode(jsonEncode(<String, Object?>{'items': items})),
      );
      expect(body.length, greaterThan(NpfFormat.isolateOffloadThresholdBytes));

      final Uint8List encoded = await NpfCodec.encode(
        metadata: _sampleMetadata(),
        bodyBytes: body,
        dekBytes: dek,
      );

      final NpfEntry decoded = await NpfCodec.decode(encoded, dekBytes: dek);
      expect(decoded.isEncrypted, isTrue);
      expect(decoded.bodyBytes, body);

      final Object? parsed = await NpfCodec.decodeJsonBody(decoded.bodyBytes);
      expect((parsed! as Map<Object?, Object?>)['items'], hasLength(1500));
    });

    test('fresh 12-byte CSPRNG nonce is generated on every encrypted write', () async {
      final Uint8List dek = _testDek();
      final Uint8List body = Uint8List.fromList(utf8.encode('same-body'));
      final Uint8List first = await NpfCodec.encode(
        metadata: _sampleMetadata(),
        bodyBytes: body,
        dekBytes: dek,
      );
      final Uint8List second = await NpfCodec.encode(
        metadata: _sampleMetadata(),
        bodyBytes: body,
        dekBytes: dek,
      );

      final int metaLen = ByteData.sublistView(first, 0, 12).getUint32(8, Endian.big);
      final Uint8List nonce1 = first.sublist(12 + metaLen, 12 + metaLen + 12);
      final Uint8List nonce2 = second.sublist(12 + metaLen, 12 + metaLen + 12);
      expect(nonce1, isNot(equals(nonce2)));
    });
  });

  group('NpfCodec AEAD tamper & wire-format fail-closed tests', () {
    test('rejects tampered metadata JSON byte (AAD binding over expiresAtMs)', () async {
      final Uint8List dek = _testDek();
      final Uint8List encoded = await NpfCodec.encode(
        metadata: _sampleMetadata(expiresAtMs: 1797840000000),
        bodyBytes: Uint8List.fromList(utf8.encode('{"ok":true}')),
        dekBytes: dek,
      );

      // Mutate '1797840000000' -> '9797840000000' inside metadata JSON (valid JSON, same length!).
      final Uint8List tampered = Uint8List.fromList(encoded);
      final int metaLen = ByteData.sublistView(tampered, 0, 12).getUint32(8, Endian.big);
      final String metaStr = utf8.decode(tampered.sublist(12, 12 + metaLen));
      final int idx = metaStr.indexOf('1797840000000');
      expect(idx, isNonNegative);
      tampered[12 + idx] = '9'.codeUnitAt(0);

      await expectLater(
        () => NpfCodec.decode(tampered, dekBytes: dek),
        throwsA(isA<NpfCorruptOrTamperedException>()),
      );
    });

    test('rejects tampered ciphertext byte', () async {
      final Uint8List dek = _testDek();
      final Uint8List encoded = await NpfCodec.encode(
        metadata: _sampleMetadata(),
        bodyBytes: Uint8List.fromList(utf8.encode('{"ok":true}')),
        dekBytes: dek,
      );
      final Uint8List tampered = Uint8List.fromList(encoded);
      final int metaLen = ByteData.sublistView(tampered, 0, 12).getUint32(8, Endian.big);
      // Flip 1 bit in ciphertext (right after 12B header + metadata + 12B nonce).
      tampered[12 + metaLen + 12] ^= 0x01;

      await expectLater(
        () => NpfCodec.decode(tampered, dekBytes: dek),
        throwsA(isA<NpfCorruptOrTamperedException>()),
      );
    });

    test('rejects tampered GCM tag byte', () async {
      final Uint8List dek = _testDek();
      final Uint8List encoded = await NpfCodec.encode(
        metadata: _sampleMetadata(),
        bodyBytes: Uint8List.fromList(utf8.encode('{"ok":true}')),
        dekBytes: dek,
      );
      final Uint8List tampered = Uint8List.fromList(encoded);
      tampered[tampered.length - 1] ^= 0x80;

      await expectLater(
        () => NpfCodec.decode(tampered, dekBytes: dek),
        throwsA(isA<NpfCorruptOrTamperedException>()),
      );
    });

    test('rejects tampered nonce byte', () async {
      final Uint8List dek = _testDek();
      final Uint8List encoded = await NpfCodec.encode(
        metadata: _sampleMetadata(),
        bodyBytes: Uint8List.fromList(utf8.encode('{"ok":true}')),
        dekBytes: dek,
      );
      final Uint8List tampered = Uint8List.fromList(encoded);
      final int metaLen = ByteData.sublistView(tampered, 0, 12).getUint32(8, Endian.big);
      tampered[12 + metaLen] ^= 0x04;

      await expectLater(
        () => NpfCodec.decode(tampered, dekBytes: dek),
        throwsA(isA<NpfCorruptOrTamperedException>()),
      );
    });

    test('rejects decryption with wrong DEK', () async {
      final Uint8List encoded = await NpfCodec.encode(
        metadata: _sampleMetadata(),
        bodyBytes: Uint8List.fromList(utf8.encode('{"ok":true}')),
        dekBytes: _testDek(1),
      );
      await expectLater(
        () => NpfCodec.decode(encoded, dekBytes: _testDek(2)),
        throwsA(isA<NpfCorruptOrTamperedException>()),
      );
    });

    test('throws NpfMissingDekException when encrypted entry decoded with null DEK', () async {
      final Uint8List encoded = await NpfCodec.encode(
        metadata: _sampleMetadata(),
        bodyBytes: Uint8List.fromList(utf8.encode('{"ok":true}')),
        dekBytes: _testDek(1),
      );
      await expectLater(
        () => NpfCodec.decode(encoded),
        throwsA(isA<NpfMissingDekException>()),
      );
    });

    test('rejects invalid magic, reserved flags, non-zero reserved, and bad metadata_len', () async {
      final Uint8List valid = await NpfCodec.encode(
        metadata: _sampleMetadata(),
        bodyBytes: Uint8List.fromList(utf8.encode('ok')),
      );

      // Bad magic
      final Uint8List badMagic = Uint8List.fromList(valid)..[0] = 0x58;
      await expectLater(
        () => NpfCodec.decode(badMagic),
        throwsA(isA<NpfCorruptOrTamperedException>()),
      );

      // Reserved flag bit set (0x0002)
      final Uint8List badFlags = Uint8List.fromList(valid);
      ByteData.sublistView(badFlags, 0, 12).setUint16(4, 0x0002, Endian.big);
      await expectLater(
        () => NpfCodec.decode(badFlags),
        throwsA(isA<NpfCorruptOrTamperedException>()),
      );

      // Non-zero reserved field
      final Uint8List badReserved = Uint8List.fromList(valid);
      ByteData.sublistView(badReserved, 0, 12).setUint16(6, 0x0001, Endian.big);
      await expectLater(
        () => NpfCodec.decode(badReserved),
        throwsA(isA<NpfCorruptOrTamperedException>()),
      );

      // metadata_len == 0
      final Uint8List zeroMeta = Uint8List.fromList(valid);
      ByteData.sublistView(zeroMeta, 0, 12).setUint32(8, 0, Endian.big);
      await expectLater(
        () => NpfCodec.decode(zeroMeta),
        throwsA(isA<NpfCorruptOrTamperedException>()),
      );

      // metadata_len > 65536
      final Uint8List hugeMeta = Uint8List.fromList(valid);
      ByteData.sublistView(hugeMeta, 0, 12).setUint32(8, 65537, Endian.big);
      await expectLater(
        () => NpfCodec.decode(hugeMeta),
        throwsA(isA<NpfCorruptOrTamperedException>()),
      );

      // Truncated file (< 12 bytes)
      await expectLater(
        () => NpfCodec.decode(Uint8List.fromList(<int>[0x4E, 0x50, 0x46])),
        throwsA(isA<NpfCorruptOrTamperedException>()),
      );
    });
  });
}
