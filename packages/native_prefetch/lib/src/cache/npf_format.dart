/// Binary format constants and entry contracts for the `.npf` (`NPF1`) dropbox.
library;

/// Constants defining the binary `NPF1` wire format (see `docs/SPEC.md` §4).
abstract final class NpfFormat {
  /// 4-byte ASCII magic header (`0x4E 0x50 0x46 0x31`).
  static const List<int> magicBytes = <int>[0x4E, 0x50, 0x46, 0x31];

  /// Magic header string.
  static const String magicString = 'NPF1';

  /// Bitmask flag indicating AES-256-GCM body encryption with header AAD.
  static const int flagBodyEncryptedAes256Gcm = 0x0001;

  /// Mask of reserved flags that MUST be zero in `NPF1`.
  static const int flagReservedMask = 0xFFFE;

  /// Fixed binary header size before JSON metadata bytes.
  static const int fixedHeaderBytes = 12;

  /// Hard ceiling on JSON metadata header byte length (`65,536` bytes).
  static const int maxMetadataBytes = 65536;

  /// AES-256-GCM nonce length in bytes.
  static const int gcmNonceBytes = 12;

  /// AES-256-GCM authentication tag length in bytes.
  static const int gcmTagBytes = 16;

  /// Payloads larger than this threshold (bytes) are decrypted and JSON-decoded
  /// off the UI isolate via `Isolate.run`.
  static const int isolateOffloadThresholdBytes = 50 * 1024;
}
