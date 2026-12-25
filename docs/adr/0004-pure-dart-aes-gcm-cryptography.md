# ADR-0004: Pure-Dart `package:cryptography` for Foreground AES-256-GCM AEAD

* **Status:** Accepted
* **Date:** 2026-12-25
* **Phase:** Phase 1
* **Related Spec / PRD:** `docs/SPEC.md` §1.1, §4.3

## Context

`native_prefetch` encrypts cached `.npf` (`NPF1`) response bodies at rest using AES-256-GCM with header AAD binding (`bytes[0 ..< 12 + metadata_len]`) and a 12-byte CSPRNG nonce. Foreground Dart adapters must decrypt these files directly via `dart:io` (offloading payloads `> 50 KB` to `Isolate.run(...)`) without pulling native C/FFI crypto libraries that complicate cross-platform builds or break `dart test` on desktop CI hosts.

## Decision

Adopt `package:cryptography` (`^2.7.0`, pure Dart) in `packages/native_prefetch/pubspec.yaml` for AES-256-GCM AEAD encryption/decryption.

## Alternatives Considered

1. **`cryptography_flutter` / Platform Channel Decryption:** Adding platform-channel round trips per cache read violates the `< 2 ms` direct `dart:io` foreground cache hit design and introduces extra plugin binaries.
2. **Native C FFI (`openssl` / `libsodium` / `boringssl`):** Increases binary size, requires per-platform native build toolchains, and violates the zero-FFI simplicity invariant.
3. **`pointycastle`:** Pure Dart, but exposes lower-level mutable cipher APIs without first-class `SecretBox` / constant-time MAC abstractions.

## Consequences

* **Positive:** Zero native FFI dependencies; identical AES-256-GCM + AAD behavior across Android, iOS, and desktop `flutter test`; constant-time MAC verification; clean `Isolate.run(...)` offloading for `> 50 KB` payloads.
* **Negative / Trade-offs:** Pure-Dart AES-GCM is slower than hardware AES-NI/ARMv8 Crypto extensions for multi-megabyte payloads, which is mitigated by the `> 50 KB` `Isolate.run(...)` offload and the 2 MB / 5 MB body size caps.
* **Invariant Impact:** Preserves strict adapter isolation (no HTTP clients or SQLite FFI in `native_prefetch`) and cross-runtime `NPF1` wire compatibility with Kotlin `javax.crypto` / Tink (Phase 2) and Swift `CryptoKit` (Phase 3).
