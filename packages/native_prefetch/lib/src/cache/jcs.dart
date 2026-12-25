/// Strict RFC 8785 JSON Canonicalization Scheme (JCS) serializer.
///
/// Implements RFC 8785 §3.2:
/// - Object keys sorted by unsigned 16-bit UTF-16 code units (§3.2.3).
/// - Numbers formatted per ECMAScript / IEEE 754 shortest round-trip (§3.2.2.3).
/// - Strings leave `/` unescaped and escape control chars U+0000..U+001F (§3.2.2.2).
/// - Rejects `NaN`, `Infinity`, and `-Infinity` (I-JSON / RFC 7493).
library;

import 'dart:convert';
import 'dart:typed_data';

/// Exception thrown when input cannot be represented as valid RFC 8785 JCS.
class JcsFormatException implements FormatException {
  const JcsFormatException(this.message, [this.source, this.offset]);

  @override
  final String message;

  @override
  final Object? source;

  @override
  final int? offset;

  @override
  String toString() => 'JcsFormatException: $message';
}

/// Pure-Dart RFC 8785 JSON Canonicalization Scheme (JCS) serializer.
abstract final class JcsSerializer {
  /// Maximum safe integer exactly representable in IEEE 754 binary64 (`2^53 - 1`).
  static const int _maxSafeInt = 9007199254740991;

  /// Canonicalizes a decoded JSON value (`null`, `bool`, `num`, `String`,
  /// `List`, `Map<String, Object?>`) into a compact RFC 8785 JCS string.
  static String canonicalize(Object? value) {
    final StringBuffer buffer = StringBuffer();
    _writeValue(value, buffer);
    return buffer.toString();
  }

  /// Parses [rawJson] and returns its RFC 8785 JCS canonical string.
  static String canonicalizeJsonString(String rawJson) {
    final Object? decoded;
    try {
      decoded = jsonDecode(rawJson);
    } on FormatException catch (e) {
      throw JcsFormatException(
        'Invalid JSON input: ${e.message}',
        e.source,
        e.offset,
      );
    }
    return canonicalize(decoded);
  }

  /// Canonicalizes [value] and encodes it as UTF-8 bytes.
  static Uint8List canonicalizeToBytes(Object? value) {
    return Uint8List.fromList(utf8.encode(canonicalize(value)));
  }

  /// Compares two strings by unsigned 16-bit UTF-16 code units (RFC 8785 §3.2.3).
  static int compareUtf16CodeUnits(String a, String b) {
    final int minLen = a.length < b.length ? a.length : b.length;
    for (int i = 0; i < minLen; i++) {
      final int diff = a.codeUnitAt(i) - b.codeUnitAt(i);
      if (diff != 0) {
        return diff;
      }
    }
    return a.length - b.length;
  }

  static void _writeValue(Object? value, StringBuffer buffer) {
    if (value == null) {
      buffer.write('null');
      return;
    }
    if (value is bool) {
      buffer.write(value ? 'true' : 'false');
      return;
    }
    if (value is int) {
      if (value >= -_maxSafeInt && value <= _maxSafeInt) {
        buffer.write(value.toString());
      } else {
        buffer.write(_formatDouble(value.toDouble()));
      }
      return;
    }
    if (value is double) {
      buffer.write(_formatDouble(value));
      return;
    }
    if (value is String) {
      _writeString(value, buffer);
      return;
    }
    if (value is List<Object?>) {
      buffer.write('[');
      for (int i = 0; i < value.length; i++) {
        if (i > 0) {
          buffer.write(',');
        }
        _writeValue(value[i], buffer);
      }
      buffer.write(']');
      return;
    }
    if (value is Map<Object?, Object?>) {
      final List<String> keys = <String>[];
      for (final Object? key in value.keys) {
        if (key is! String) {
          throw JcsFormatException(
            'JSON object keys must be strings, found ${key.runtimeType}.',
          );
        }
        keys.add(key);
      }
      keys.sort(compareUtf16CodeUnits);

      buffer.write('{');
      for (int i = 0; i < keys.length; i++) {
        if (i > 0) {
          buffer.write(',');
        }
        final String key = keys[i];
        _writeString(key, buffer);
        buffer.write(':');
        _writeValue(value[key], buffer);
      }
      buffer.write('}');
      return;
    }

    throw JcsFormatException(
      'Unsupported JSON value type: ${value.runtimeType}.',
    );
  }

  /// Formats a `double` per ECMAScript `Number::toString` / RFC 8785 §3.2.2.3.
  static String _formatDouble(double value) {
    if (value.isNaN || value.isInfinite) {
      throw JcsFormatException(
        'Non-finite numbers are not allowed in RFC 8785 JCS: $value',
      );
    }
    if (value == 0.0) {
      // Covers both +0.0 and -0.0.
      return '0';
    }

    String raw = value.toString();
    final int expIndex = raw.indexOf('e');
    if (expIndex != -1) {
      String mantissa = raw.substring(0, expIndex);
      String exponent = raw.substring(expIndex + 1);
      if (mantissa.endsWith('.0')) {
        mantissa = mantissa.substring(0, mantissa.length - 2);
      }
      if (!exponent.startsWith('+') && !exponent.startsWith('-')) {
        exponent = '+$exponent';
      }
      final String sign = exponent[0];
      String digits = exponent.substring(1);
      while (digits.length > 1 && digits.startsWith('0')) {
        digits = digits.substring(1);
      }
      return '${mantissa}e$sign$digits';
    }

    if (raw.endsWith('.0')) {
      raw = raw.substring(0, raw.length - 2);
    }
    return raw;
  }

  /// Serializes a string per RFC 8785 §3.2.2.2 (leaves `/` unescaped).
  static void _writeString(String value, StringBuffer buffer) {
    buffer.write('"');
    for (int i = 0; i < value.length; i++) {
      final int unit = value.codeUnitAt(i);
      switch (unit) {
        case 0x08:
          buffer.write(r'\b');
        case 0x09:
          buffer.write(r'\t');
        case 0x0A:
          buffer.write(r'\n');
        case 0x0C:
          buffer.write(r'\f');
        case 0x0D:
          buffer.write(r'\r');
        case 0x22:
          buffer.write(r'\"');
        case 0x5C:
          buffer.write(r'\\');
        default:
          if (unit < 0x20) {
            buffer.write(r'\u00');
            buffer.write(unit.toRadixString(16).padLeft(2, '0'));
          } else {
            buffer.writeCharCode(unit);
          }
      }
    }
    buffer.write('"');
  }
}
