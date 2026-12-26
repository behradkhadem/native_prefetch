import CryptoKit
import Foundation

/// Errors thrown when encoding or decoding `NPF1` files.
public enum NpfCodecError: Error, Equatable, LocalizedError {
    case corruptOrTampered(String)
    case missingDek
    case invalidDekLength(Int)
    case metadataTooLarge(Int)

    public var errorDescription: String? {
        switch self {
        case .corruptOrTampered(let msg): return "NPF1 corrupt or tampered: \(msg)"
        case .missingDek: return "Encrypted NPF1 entry requires a 32-byte DEK."
        case .invalidDekLength(let len): return "DEK must be exactly 32 bytes (got \(len))."
        case .metadataTooLarge(let len): return "NPF1 metadata exceeds 65536 bytes (got \(len))."
        }
    }
}

/// Binary `NPF1` wire format codec with CryptoKit AES-256-GCM AEAD encryption.
///
/// Implements `docs/SPEC.md` §4.1–§4.3 bit-for-bit identically to Dart and Kotlin:
/// - `[0..3]` Magic `"NPF1"` (`0x4E 0x50 0x46 0x31`)
/// - `[4..5]` `flags` (`UInt16` big-endian; `0x0001` = AES-256-GCM encrypted; `0xFFFE` MUST be 0)
/// - `[6..7]` `reserved` (`UInt16` big-endian; MUST be `0x0000`)
/// - `[8..11]` `metadata_len` (`UInt32` big-endian; `1...65536`)
/// - `[12 ..< 12 + metadata_len]` UTF-8 JSON metadata header
/// - `[12 + metadata_len ..< end]` Raw body or `[12B nonce][ciphertext][16B GCM tag]`
///
/// AAD for AES-256-GCM is the exact byte slice `fileBytes[0 ..< 12 + metadata_len]`.
public enum NpfCodec {
    public static let magicBytes: [UInt8] = [0x4E, 0x50, 0x46, 0x31] // "NPF1"
    public static let headerFixedSize = 12
    public static let flagEncryptedAes256Gcm: UInt16 = 0x0001
    public static let nonceLength = 12
    public static let gcmTagLength = 16
    public static let dekLength = 32
    public static let maxMetadataBytes = NativePrefetchCoreVersion.maxMetadataBytes

    /// Encodes `metadata` and `body` into an `NPF1` binary blob.
    /// When `dek` is non-nil, generates a fresh 12-byte CSPRNG nonce and encrypts
    /// `body` with AES-256-GCM binding `bytes[0 ..< 12 + metadata_len]` as AAD.
    public static func encode(
        metadata: NpfMetadata,
        body: Data,
        dek: Data? = nil
    ) throws -> Data {
        let metadataJson = try metadata.toJsonString()
        return try encodeRawMetadata(
            metadataJsonBytes: Data(metadataJson.utf8),
            body: body,
            dek: dek
        )
    }

    /// Encodes pre-serialized UTF-8 `metadataJsonBytes` and `body` into an `NPF1` blob.
    public static func encodeRawMetadata(
        metadataJsonBytes: Data,
        body: Data,
        dek: Data? = nil
    ) throws -> Data {
        guard !metadataJsonBytes.isEmpty, metadataJsonBytes.count <= maxMetadataBytes else {
            throw NpfCodecError.metadataTooLarge(metadataJsonBytes.count)
        }
        if let dek, dek.count != dekLength {
            throw NpfCodecError.invalidDekLength(dek.count)
        }

        let isEncrypted = dek != nil
        let flags: UInt16 = isEncrypted ? flagEncryptedAes256Gcm : 0x0000
        let metaLen = UInt32(metadataJsonBytes.count)

        var header = Data(capacity: headerFixedSize + metadataJsonBytes.count)
        header.append(contentsOf: magicBytes)
        appendUInt16BE(flags, to: &header)
        appendUInt16BE(0x0000, to: &header)
        appendUInt32BE(metaLen, to: &header)
        header.append(metadataJsonBytes)

        if let dek {
            let key = SymmetricKey(data: dek)
            let nonce = AES.GCM.Nonce()
            let sealed: AES.GCM.SealedBox
            do {
                sealed = try AES.GCM.seal(body, using: key, nonce: nonce, authenticating: header)
            } catch {
                throw NpfCodecError.corruptOrTampered("AES-256-GCM seal failed: \(error.localizedDescription)")
            }

            var out = Data(capacity: header.count + nonceLength + sealed.ciphertext.count + gcmTagLength)
            out.append(header)
            out.append(contentsOf: nonce)
            out.append(sealed.ciphertext)
            out.append(sealed.tag)
            return out
        } else {
            var out = Data(capacity: header.count + body.count)
            out.append(header)
            out.append(body)
            return out
        }
    }

    /// Reads only the unencrypted `NpfMetadata` header without decrypting the body.
    public static func decodeMetadataOnly(_ data: Data) throws -> (metadata: NpfMetadata, isEncrypted: Bool, headerEnd: Int) {
        guard data.count >= headerFixedSize else {
            throw NpfCodecError.corruptOrTampered("File shorter than 12-byte NPF1 header.")
        }

        let start = data.startIndex
        for i in 0..<4 {
            if data[start + i] != magicBytes[i] {
                throw NpfCodecError.corruptOrTampered("Invalid NPF1 magic bytes.")
            }
        }

        let flags = readUInt16BE(data, offset: 4)
        if (flags & ~flagEncryptedAes256Gcm) != 0 {
            throw NpfCodecError.corruptOrTampered("Reserved flag bits set: 0x\(String(flags, radix: 16)).")
        }

        let reserved = readUInt16BE(data, offset: 6)
        if reserved != 0 {
            throw NpfCodecError.corruptOrTampered("Non-zero reserved field: \(reserved).")
        }

        let metadataLen = Int(readUInt32BE(data, offset: 8))
        guard metadataLen > 0, metadataLen <= maxMetadataBytes else {
            throw NpfCodecError.corruptOrTampered("Invalid metadata_len: \(metadataLen).")
        }

        let headerEnd = headerFixedSize + metadataLen
        guard headerEnd <= data.count else {
            throw NpfCodecError.corruptOrTampered("Truncated metadata section.")
        }

        let metaSlice = data[(start + headerFixedSize)..<(start + headerEnd)]
        let metadata = try NpfMetadata.fromJsonData(Data(metaSlice))
        let isEncrypted = (flags & flagEncryptedAes256Gcm) != 0
        return (metadata, isEncrypted, headerEnd)
    }

    /// Fully decodes and (when encrypted) authenticates + decrypts an `NPF1` file.
    public static func decode(_ data: Data, dek: Data? = nil) throws -> DecodedNpfEntry {
        let (metadata, isEncrypted, headerEnd) = try decodeMetadataOnly(data)
        let start = data.startIndex
        let payloadSlice = data[(start + headerEnd)..<data.endIndex]

        if !isEncrypted {
            return DecodedNpfEntry(
                metadata: metadata,
                body: Data(payloadSlice),
                isEncrypted: false
            )
        }

        guard let dek else {
            throw NpfCodecError.missingDek
        }
        guard dek.count == dekLength else {
            throw NpfCodecError.invalidDekLength(dek.count)
        }
        guard payloadSlice.count >= nonceLength + gcmTagLength else {
            throw NpfCodecError.corruptOrTampered("Encrypted payload shorter than 28 bytes.")
        }

        let aadSlice = data[start..<(start + headerEnd)]
        let pStart = payloadSlice.startIndex
        let nonceSlice = payloadSlice[pStart..<(pStart + nonceLength)]
        let tagStart = payloadSlice.endIndex - gcmTagLength
        let ciphertextSlice = payloadSlice[(pStart + nonceLength)..<tagStart]
        let tagSlice = payloadSlice[tagStart..<payloadSlice.endIndex]

        do {
            let nonce = try AES.GCM.Nonce(data: nonceSlice)
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertextSlice, tag: tagSlice)
            let plaintext = try AES.GCM.open(box, using: SymmetricKey(data: dek), authenticating: aadSlice)
            return DecodedNpfEntry(
                metadata: metadata,
                body: plaintext,
                isEncrypted: true
            )
        } catch {
            throw NpfCodecError.corruptOrTampered("AES-256-GCM authentication/decryption failed.")
        }
    }

    private static func appendUInt16BE(_ value: UInt16, to data: inout Data) {
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private static func appendUInt32BE(_ value: UInt32, to data: inout Data) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private static func readUInt16BE(_ data: Data, offset: Int) -> UInt16 {
        let i = data.startIndex + offset
        return (UInt16(data[i]) << 8) | UInt16(data[i + 1])
    }

    private static func readUInt32BE(_ data: Data, offset: Int) -> UInt32 {
        let i = data.startIndex + offset
        return (UInt32(data[i]) << 24)
            | (UInt32(data[i + 1]) << 16)
            | (UInt32(data[i + 2]) << 8)
            | UInt32(data[i + 3])
    }
}
