# ADR-0005: Pure-Kotlin JSON AST & RFC 8785 JCS Serializer on Android

* **Status:** Accepted
* **Date:** 2026-12-25
* **Context:** Phase 2 — Android Native Core (`packages/native_prefetch/android`)

## Context & Problem

Android's built-in `org.json.JSONObject` has two major drawbacks for `native_prefetch`:
1. In pure JVM unit tests (`testDebugUnitTest`), `android.jar` stubs out `org.json.*` methods to throw `RuntimeException("Method ... not mocked")`, blocking fast unit testing without Robolectric.
2. `org.json` does not guarantee RFC 8785 JCS compliance (UTF-16 code-unit key sorting, unescaped `/`, strict I-JSON rejection of `NaN`/`Infinity`, and ECMAScript `Number::toString` formatting).
3. Furthermore, Java's `Double.toString(Double.MIN_VALUE)` returns `"4.9E-324"`, whereas ECMAScript / RFC 8785 §3.2.2.3 specifies `"5e-324"`, causing a cache-key mismatch on `jcs_number_ieee754_extremes` unless handled explicitly.

## Decision

Implement a zero-dependency pure-Kotlin JSON parser, AST (`JsonValue`), JSON-path extractor, and strict RFC 8785 JCS serializer in [`JsonAst.kt`](../../packages/native_prefetch/android/src/main/kotlin/dev/nativeprefetch/native_prefetch/JsonAst.kt), with explicit ECMAScript `Number::toString` formatting including the `Double.MIN_VALUE` -> `"5e-324"` rule.

## Consequences

* **Positive:** Zero external JSON library dependencies (no Gson/Moshi/kotlinx.serialization transitive conflicts), 100% pass on all 86 vectors in `spec/canonicalization_vectors.json`, safe AST-based `POST` `bodyTemplate` placeholder substitution, and fast pure-JVM JUnit 5 tests without Robolectric.
* **Negative:** We own ~380 lines of JSON parser/serializer code (well-covered by conformance and negative-input tests).
