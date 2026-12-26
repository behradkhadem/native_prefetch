/// Binary `NPF1` encoder/decoder with AES-256-GCM AEAD and `Isolate.run` offload.
///
/// Implements `docs/SPEC.md` §4.1–§4.3.
library;

import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'npf_format.dart';
import 'npf_models.dart';

/// Codec for reading and writing immutable `NPF1` binary cache files.
abstract final class NpfCodec {
  static final Random _secureRandom = Random.secure();

  /// Parses only the `NPF1` fixed header and metadata JSON without decrypting
  /// the payload body, for lightweight debug inspection.
  static NpfEntrySummary decodeSummary(
    Uint8List bytes, {
    required String cacheKey,
  }) {
    if (bytes.length < NpfFormat.fixedHeaderBytes) {
      throw const NpfCorruptOrTamperedException(
        'NPF1 file shorter than 12-byte fixed header.',
      );
    }
    for (int i = 0; i < 4; i++) {
      if (bytes[i] != NpfFormat.magicBytes[i]) {
        throw const NpfCorruptOrTamperedException('Invalid NPF1 magic bytes.');
      }
    }
    final ByteData headerView = ByteData.sublistView(
      bytes,
      0,
      NpfFormat.fixedHeaderBytes,
    );
    final int flags = headerView.getUint16(4, Endian.big);
    final int reserved = headerView.getUint16(6, Endian.big);
    final int metadataLen = headerView.getUint32(8, Endian.big);
    if ((flags & ~NpfFormat.flagBodyEncryptedAes256Gcm) != 0 || reserved != 0) {
      throw const NpfCorruptOrTamperedException('Invalid NPF1 header flags.');
    }
    if (metadataLen == 0 ||
        metadataLen > NpfFormat.maxMetadataBytes ||
        NpfFormat.fixedHeaderBytes + metadataLen > bytes.length) {
      throw const NpfCorruptOrTamperedException(
        'Invalid NPF1 metadata length.',
      );
    }
    final String metaJsonStr = utf8.decode(
      bytes.sublist(
        NpfFormat.fixedHeaderBytes,
        NpfFormat.fixedHeaderBytes + metadataLen,
      ),
    );
    final Object? decoded = jsonDecode(metaJsonStr);
    if (decoded is! Map<Object?, Object?>) {
      throw const NpfCorruptOrTamperedException(
        'NPF1 metadata is not a JSON object.',
      );
    }
    final NpfMetadata metadata = NpfMetadata.fromJson(
      decoded.map<String, Object?>(
        (Object? k, Object? v) => MapEntry<String, Object?>(k.toString(), v),
      ),
    );
    return NpfEntrySummary(
      cacheKey: cacheKey,
      metadata: metadata,
      isEncrypted: (flags & NpfFormat.flagBodyEncryptedAes256Gcm) != 0,
      totalFileBytes: bytes.length,
    );
  }

  /// Encodes [metadata] and [bodyBytes] into an `NPF1` binary byte buffer.
  ///
  /// When [dekBytes] is provided (must be 32 bytes), sets
  /// [NpfFormat.flagBodyEncryptedAes256Gcm], generates a fresh 12-byte CSPRNG
  /// nonce (unless [nonceOverrideForTesting] is supplied), and encrypts
  /// [bodyBytes] using AES-256-GCM with AAD = `bytes[0 ..< 12 + metadata_len]`.
  static Future<Uint8List> encode({
    required NpfMetadata metadata,
    required Uint8List bodyBytes,
    Uint8List? dekBytes,
    Uint8List? nonceOverrideForTesting,
  }) async {
    final Uint8List metadataBytes = Uint8List.fromList(
      utf8.encode(jsonEncode(metadata.toJson())),
    );
    if (metadataBytes.isEmpty ||
        metadataBytes.length > NpfFormat.maxMetadataBytes) {
      throw ArgumentError(
        'NPF1 metadata length must be in 1..${NpfFormat.maxMetadataBytes}, '
        'got ${metadataBytes.length}.',
      );
    }

    final bool encrypt = dekBytes != null;
    if (encrypt && dekBytes.length != 32) {
      throw ArgumentError(
        'AES-256-GCM DEK must be exactly 32 bytes, got ${dekBytes.length}.',
      );
    }

    final int flags = encrypt ? NpfFormat.flagBodyEncryptedAes256Gcm : 0;
    final int headerAndMetaLen =
        NpfFormat.fixedHeaderBytes + metadataBytes.length;

    // Build 12-byte big-endian fixed header + UTF-8 JSON metadata (exact AAD).
    final Uint8List headerAndMeta = Uint8List(headerAndMetaLen);
    headerAndMeta.setRange(0, 4, NpfFormat.magicBytes);
    final ByteData headerView = ByteData.sublistView(headerAndMeta);
    headerView.setUint16(4, flags, Endian.big);
    headerView.setUint16(6, 0, Endian.big);
    headerView.setUint32(8, metadataBytes.length, Endian.big);
    headerAndMeta.setRange(
      NpfFormat.fixedHeaderBytes,
      headerAndMetaLen,
      metadataBytes,
    );

    if (!encrypt) {
      final Uint8List output = Uint8List(headerAndMetaLen + bodyBytes.length);
      output.setRange(0, headerAndMetaLen, headerAndMeta);
      output.setRange(headerAndMetaLen, output.length, bodyBytes);
      return output;
    }

    final Uint8List nonce;
    if (nonceOverrideForTesting != null) {
      if (nonceOverrideForTesting.length != NpfFormat.gcmNonceBytes) {
        throw ArgumentError(
          'AES-256-GCM nonce must be ${NpfFormat.gcmNonceBytes} bytes.',
        );
      }
      nonce = nonceOverrideForTesting;
    } else {
      nonce = Uint8List(NpfFormat.gcmNonceBytes);
      for (int i = 0; i < nonce.length; i++) {
        nonce[i] = _secureRandom.nextInt(256);
      }
    }

    final ({Uint8List cipherText, Uint8List tag}) encrypted =
        await _encryptAesGcm(
          plainText: bodyBytes,
          dekBytes: dekBytes,
          nonce: nonce,
          aad: headerAndMeta,
        );

    final int totalLen =
        headerAndMetaLen +
        NpfFormat.gcmNonceBytes +
        encrypted.cipherText.length +
        NpfFormat.gcmTagBytes;
    final Uint8List output = Uint8List(totalLen);
    int offset = 0;
    output.setRange(offset, offset + headerAndMetaLen, headerAndMeta);
    offset += headerAndMetaLen;
    output.setRange(offset, offset + NpfFormat.gcmNonceBytes, nonce);
    offset += NpfFormat.gcmNonceBytes;
    output.setRange(
      offset,
      offset + encrypted.cipherText.length,
      encrypted.cipherText,
    );
    offset += encrypted.cipherText.length;
    output.setRange(offset, offset + NpfFormat.gcmTagBytes, encrypted.tag);
    return output;
  }

  /// Decodes and validates an `NPF1` binary file.
  ///
  /// Throws [NpfCorruptOrTamperedException] on any magic, header, JSON, length,
  /// or AEAD authentication failure.
  /// Throws [NpfMissingDekException] if the file is encrypted and [dekBytes] is null.
  ///
  /// Automatically offloads AES-256-GCM decryption to `Isolate.run(...)` when
  /// the ciphertext exceeds [NpfFormat.isolateOffloadThresholdBytes] (`50 KB`).
  static Future<NpfEntry> decode(
    Uint8List fileBytes, {
    Uint8List? dekBytes,
    String cacheKey = '',
  }) async {
    if (fileBytes.length < NpfFormat.fixedHeaderBytes) {
      throw NpfCorruptOrTamperedException(
        'File shorter than ${NpfFormat.fixedHeaderBytes}-byte NPF1 header '
        '(${fileBytes.length} bytes).',
      );
    }

    // Validate 4-byte magic "NPF1".
    for (int i = 0; i < 4; i++) {
      if (fileBytes[i] != NpfFormat.magicBytes[i]) {
        throw const NpfCorruptOrTamperedException('Invalid NPF1 magic bytes.');
      }
    }

    final ByteData headerView = ByteData.sublistView(
      fileBytes,
      0,
      NpfFormat.fixedHeaderBytes,
    );
    final int flags = headerView.getUint16(4, Endian.big);
    final int reserved = headerView.getUint16(6, Endian.big);
    final int metadataLen = headerView.getUint32(8, Endian.big);

    if ((flags & NpfFormat.flagReservedMask) != 0) {
      throw NpfCorruptOrTamperedException(
        'Reserved NPF1 flag bits set: 0x${flags.toRadixString(16)}.',
      );
    }
    if (reserved != 0) {
      throw NpfCorruptOrTamperedException(
        'Non-zero NPF1 reserved field: 0x${reserved.toRadixString(16)}.',
      );
    }
    if (metadataLen == 0 || metadataLen > NpfFormat.maxMetadataBytes) {
      throw NpfCorruptOrTamperedException(
        'Invalid NPF1 metadata_len: $metadataLen.',
      );
    }

    final int payloadOffset = NpfFormat.fixedHeaderBytes + metadataLen;
    if (payloadOffset > fileBytes.length) {
      throw NpfCorruptOrTamperedException(
        'NPF1 metadata_len ($metadataLen) exceeds file size (${fileBytes.length}).',
      );
    }

    // Parse and validate JSON metadata header.
    final NpfMetadata metadata = _parseMetadata(
      Uint8List.sublistView(fileBytes, NpfFormat.fixedHeaderBytes, payloadOffset),
    );

    final bool isEncrypted = (flags & NpfFormat.flagBodyEncryptedAes256Gcm) != 0;
    if (!isEncrypted) {
      final Uint8List bodyBytes = Uint8List.fromList(
        fileBytes.sublist(payloadOffset),
      );
      return NpfEntry(
        cacheKey: cacheKey,
        metadata: metadata,
        bodyBytes: bodyBytes,
        isEncrypted: false,
        totalFileBytes: fileBytes.length,
      );
    }

    if (dekBytes == null) {
      throw const NpfMissingDekException();
    }
    if (dekBytes.length != 32) {
      throw NpfCorruptOrTamperedException(
        'Invalid AES-256-GCM DEK length: ${dekBytes.length}.',
      );
    }

    final int payloadLen = fileBytes.length - payloadOffset;
    const int minEncryptedPayload =
        NpfFormat.gcmNonceBytes + NpfFormat.gcmTagBytes;
    if (payloadLen < minEncryptedPayload) {
      throw NpfCorruptOrTamperedException(
        'Encrypted NPF1 payload too short ($payloadLen bytes < $minEncryptedPayload).',
      );
    }

    final Uint8List aad = Uint8List.fromList(
      fileBytes.sublist(0, payloadOffset),
    );
    final Uint8List nonce = Uint8List.fromList(
      fileBytes.sublist(payloadOffset, payloadOffset + NpfFormat.gcmNonceBytes),
    );
    final int cipherEnd = fileBytes.length - NpfFormat.gcmTagBytes;
    final Uint8List cipherText = Uint8List.fromList(
      fileBytes.sublist(payloadOffset + NpfFormat.gcmNonceBytes, cipherEnd),
    );
    final Uint8List tag = Uint8List.fromList(fileBytes.sublist(cipherEnd));
    final Uint8List keyCopy = Uint8List.fromList(dekBytes);

    final Uint8List decryptedBody;
    try {
      if (cipherText.length > NpfFormat.isolateOffloadThresholdBytes) {
        decryptedBody = await Isolate.run<Uint8List>(
          () => _decryptAesGcm(
            cipherText: cipherText,
            dekBytes: keyCopy,
            nonce: nonce,
            tag: tag,
            aad: aad,
          ),
        );
      } else {
        decryptedBody = await _decryptAesGcm(
          cipherText: cipherText,
          dekBytes: keyCopy,
          nonce: nonce,
          tag: tag,
          aad: aad,
        );
      }
    } on SecretBoxAuthenticationError catch (e) {
      throw NpfCorruptOrTamperedException(
        'AES-256-GCM authentication tag verification failed (tampered header or body).',
        e,
      );
    } catch (e) {
      throw NpfCorruptOrTamperedException(
        'AES-256-GCM decryption failed.',
        e,
      );
    }

    return NpfEntry(
      cacheKey: cacheKey,
      metadata: metadata,
      bodyBytes: decryptedBody,
      isEncrypted: true,
      totalFileBytes: fileBytes.length,
    );
  }

  /// Decodes UTF-8 JSON body bytes, automatically offloading to `Isolate.run`
  /// when [bodyBytes] exceeds [NpfFormat.isolateOffloadThresholdBytes] (`50 KB`).
  static Future<Object?> decodeJsonBody(Uint8List bodyBytes) async {
    if (bodyBytes.length > NpfFormat.isolateOffloadThresholdBytes) {
      final Uint8List copy = Uint8List.fromList(bodyBytes);
      return Isolate.run<Object?>(() => jsonDecode(utf8.decode(copy)));
    }
    return jsonDecode(utf8.decode(bodyBytes));
  }

  static NpfMetadata _parseMetadata(Uint8List metadataBytes) {
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(metadataBytes));
    } catch (e) {
      throw NpfCorruptOrTamperedException(
        'Failed to decode NPF1 metadata JSON.',
        e,
      );
    }
    if (decoded is! Map<Object?, Object?>) {
      throw const NpfCorruptOrTamperedException(
        'NPF1 metadata must be a JSON object.',
      );
    }
    final Map<String, Object?> typed = <String, Object?>{};
    for (final MapEntry<Object?, Object?> entry in decoded.entries) {
      if (entry.key is! String) {
        throw const NpfCorruptOrTamperedException(
          'NPF1 metadata keys must be strings.',
        );
      }
      typed[entry.key! as String] = entry.value;
    }
    return NpfMetadata.fromJson(typed);
  }

  static Future<({Uint8List cipherText, Uint8List tag})> _encryptAesGcm({
    required Uint8List plainText,
    required Uint8List dekBytes,
    required Uint8List nonce,
    required Uint8List aad,
  }) async {
    final AesGcm algorithm = AesGcm.with256bits();
    final SecretBox box = await algorithm.encrypt(
      plainText,
      secretKey: SecretKey(dekBytes),
      nonce: nonce,
      aad: aad,
    );
    return (
      cipherText: Uint8List.fromList(box.cipherText),
      tag: Uint8List.fromList(box.mac.bytes),
    );
  }

  static Future<Uint8List> _decryptAesGcm({
    required Uint8List cipherText,
    required Uint8List dekBytes,
    required Uint8List nonce,
    required Uint8List tag,
    required Uint8List aad,
  }) async {
    final AesGcm algorithm = AesGcm.with256bits();
    final SecretBox box = SecretBox(
      cipherText,
      nonce: nonce,
      mac: Mac(tag),
    );
    final List<int> clearBytes = await algorithm.decrypt(
      box,
      secretKey: SecretKey(dekBytes),
      aad: aad,
    );
    return Uint8List.fromList(clearBytes);
  }
}
