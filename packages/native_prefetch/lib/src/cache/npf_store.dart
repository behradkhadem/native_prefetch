/// Lock-free foreground `dart:io` reader and O(k) tag invalidator for `.npf` files.
///
/// Implements `docs/SPEC.md` §3.2 and §4.4:
/// - Foreground reads are strictly read-only (`open`/`read`/`close`; no `mtime` touch).
/// - `consumeOnce` validates/decrypts first, then unlinks entry + tag ignoring `ENOENT`.
/// - `invalidateEndpoint` lists ONLY `tags/<endpointId>/` without opening `.npf` files.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'npf_codec.dart';
import 'npf_models.dart';

/// Direct `dart:io` interface to the shared `<cache_root>` dropbox directory.
class NpfCacheStore {
  NpfCacheStore({required this.cacheDirPath});

  final String cacheDirPath;

  Directory get entriesDir => Directory(_join(cacheDirPath, 'entries'));
  Directory get tagsDir => Directory(_join(cacheDirPath, 'tags'));
  Directory get logsDir => Directory(_join(cacheDirPath, 'logs'));

  File entryFile(String cacheKey) =>
      File(_join(entriesDir.path, '$cacheKey.npf'));

  Directory endpointTagDir(String endpointId) =>
      Directory(_join(tagsDir.path, endpointId));

  File tagFile(String endpointId, String cacheKey) =>
      File(_join(endpointTagDir(endpointId).path, cacheKey));

  /// Reads, validates, and optionally decrypts `entries/<cacheKey>.npf`.
  ///
  /// Strictly read-only: never modifies `mtime` or writes to disk.
  /// Corrupt or tampered entries return [NpfReadStatus.corruptOrTampered] so
  /// foreground callers fall through cleanly to the network.
  Future<NpfReadResult> readEntry(
    String cacheKey, {
    Uint8List? dekBytes,
    int? nowMs,
    bool allowExpired = false,
  }) async {
    final File file = entryFile(cacheKey);
    final Uint8List bytes;
    try {
      bytes = await file.readAsBytes();
    } on PathNotFoundException {
      return const NpfReadResult(status: NpfReadStatus.miss);
    } on FileSystemException catch (e) {
      if (e.osError?.errorCode == 2 /* ENOENT */) {
        return const NpfReadResult(status: NpfReadStatus.miss);
      }
      return NpfReadResult(
        status: NpfReadStatus.corruptOrTampered,
        errorDetail: 'Failed to read NPF file: ${e.message}',
      );
    }

    final NpfEntry entry;
    try {
      entry = await NpfCodec.decode(
        bytes,
        dekBytes: dekBytes,
        cacheKey: cacheKey,
      );
    } on NpfMissingDekException catch (e) {
      return NpfReadResult(
        status: NpfReadStatus.missingDek,
        errorDetail: e.message,
      );
    } on NpfCorruptOrTamperedException catch (e) {
      return NpfReadResult(
        status: NpfReadStatus.corruptOrTampered,
        errorDetail: e.message,
      );
    }

    final int checkNowMs = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    if (!allowExpired && entry.metadata.isExpired(checkNowMs)) {
      return NpfReadResult(
        status: NpfReadStatus.expired,
        entry: entry,
      );
    }

    return NpfReadResult(
      status: NpfReadStatus.hit,
      entry: entry,
    );
  }

  /// Reads, validates/decrypts `entries/<cacheKey>.npf`, and immediately deletes
  /// both the entry and its `tags/<endpointId>/<cacheKey>` marker on hit.
  ///
  /// Ignores `PathNotFoundException` if deleted concurrently.
  Future<NpfReadResult> consumeOnce(
    String cacheKey, {
    Uint8List? dekBytes,
    int? nowMs,
  }) async {
    final NpfReadResult result = await readEntry(
      cacheKey,
      dekBytes: dekBytes,
      nowMs: nowMs,
    );
    if (result.isHit && result.entry != null) {
      await invalidateKey(
        cacheKey,
        endpointId: result.entry!.metadata.endpointId,
      );
    }
    return result;
  }

  /// O(k) tag-based invalidation (`docs/SPEC.md` §4.4).
  ///
  /// Lists ONLY `tags/<endpointId>/`, deletes each matching `entries/<key>.npf`
  /// and tag marker without opening any `.npf` file.
  /// Returns the number of cache keys invalidated.
  Future<int> invalidateEndpoint(String endpointId) async {
    final Directory dir = endpointTagDir(endpointId);
    if (!await dir.exists()) {
      return 0;
    }
    int removed = 0;
    await for (final FileSystemEntity entity in dir.list(followLinks: false)) {
      if (entity is! File) {
        continue;
      }
      final String cacheKey = _basename(entity.path);
      await _deleteIfExists(entryFile(cacheKey));
      await _deleteIfExists(entity);
      removed += 1;
    }
    return removed;
  }

  /// Deletes a single entry and its optional tag marker, ignoring `ENOENT`.
  Future<void> invalidateKey(String cacheKey, {String? endpointId}) async {
    await _deleteIfExists(entryFile(cacheKey));
    if (endpointId != null && endpointId.isNotEmpty) {
      await _deleteIfExists(tagFile(endpointId, cacheKey));
    }
  }

  /// Lists metadata summaries for all readable `.npf` files in `entries/`.
  ///
  /// Strictly read-only; skips corrupt or concurrently deleted files.
  /// Sorted by `fetchedAtMs` descending (newest first).
  Future<List<NpfEntrySummary>> listEntrySummaries() async {
    final Directory dir = entriesDir;
    if (!await dir.exists()) {
      return const <NpfEntrySummary>[];
    }
    final List<NpfEntrySummary> summaries = <NpfEntrySummary>[];
    await for (final FileSystemEntity entity in dir.list(followLinks: false)) {
      if (entity is! File) {
        continue;
      }
      final String name = _basename(entity.path);
      if (!name.endsWith('.npf')) {
        continue;
      }
      final String cacheKey = name.substring(0, name.length - 4);
      try {
        final Uint8List bytes = await entity.readAsBytes();
        summaries.add(NpfCodec.decodeSummary(bytes, cacheKey: cacheKey));
      } catch (_) {
        // Ignore corrupt or concurrently deleted files during inspection.
      }
    }
    summaries.sort(
      (NpfEntrySummary a, NpfEntrySummary b) =>
          b.metadata.fetchedAtMs.compareTo(a.metadata.fetchedAtMs),
    );
    return summaries;
  }

  /// Atomic tag-first `.npf` write helper for unit & cross-runtime tests.
  ///
  /// Follows `docs/SPEC.md` §4.4 write protocol:
  /// 1. Create zero-byte `tags/<endpointId>/<cacheKey>` first.
  /// 2. Write full `NPF1` payload to `entries/<cacheKey>.npf.tmp.<pid>.<ts>`.
  /// 3. Flush and atomically `rename()` to `entries/<cacheKey>.npf`.
  @visibleForTesting
  Future<File> writeEntryAtomicForTesting({
    required String cacheKey,
    required NpfMetadata metadata,
    required Uint8List bodyBytes,
    Uint8List? dekBytes,
    Uint8List? nonceOverrideForTesting,
  }) async {
    final Uint8List encoded = await NpfCodec.encode(
      metadata: metadata,
      bodyBytes: bodyBytes,
      dekBytes: dekBytes,
      nonceOverrideForTesting: nonceOverrideForTesting,
    );

    final Directory tagDirectory = endpointTagDir(metadata.endpointId);
    await tagDirectory.create(recursive: true);
    await tagFile(metadata.endpointId, cacheKey).writeAsBytes(
      const <int>[],
      flush: true,
    );

    await entriesDir.create(recursive: true);
    final File tempFile = File(
      _join(
        entriesDir.path,
        '$cacheKey.npf.tmp.$pid.${DateTime.now().microsecondsSinceEpoch}',
      ),
    );
    await tempFile.writeAsBytes(encoded, flush: true);

    final File finalFile = entryFile(cacheKey);
    return tempFile.rename(finalFile.path);
  }

  static Future<void> _deleteIfExists(File file) async {
    try {
      await file.delete();
    } on PathNotFoundException {
      // Ignore concurrent deletion.
    } on FileSystemException catch (e) {
      final int? code = e.osError?.errorCode;
      if (code == 2 /* ENOENT */ || code == 32 /* Windows ERROR_SHARING_VIOLATION */) {
        return;
      }
      rethrow;
    }
  }

  static String _join(String a, String b) {
    if (a.endsWith('/') || a.endsWith(r'\')) {
      return '$a$b';
    }
    return '$a${Platform.pathSeparator}$b';
  }

  static String _basename(String path) {
    final int slash = path.lastIndexOf('/');
    final int backslash = path.lastIndexOf(r'\');
    final int sep = slash > backslash ? slash : backslash;
    return sep == -1 ? path : path.substring(sep + 1);
  }
}
