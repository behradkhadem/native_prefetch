# ADR-0003: Native Dart Pub Workspaces for Monorepo Management

* **Status:** Accepted
* **Date:** 2026-12-25
* **Phase:** Phase 0 (Repository Initialization)
* **Related Docs:** [`pubspec.yaml`](../../pubspec.yaml), [`docs/harness.md`](../harness.md)

## Context & Trigger

`native_prefetch` ships four tightly-scoped Dart/Flutter packages (`native_prefetch`, `native_prefetch_dio`, `native_prefetch_http`, `native_prefetch_rhttp`) plus `packages/native_prefetch/example`. Historically, Flutter monorepos relied on third-party tools (such as `melos`) or `dependency_overrides` with relative `path:` links that must be carefully stripped or managed before publishing to `pub.dev`.

Our verified SDK baseline is Dart `3.13.4` / Flutter `3.47.5`, which includes first-class native **Dart Pub Workspaces** (`workspace:` in root `pubspec.yaml` + `resolution: workspace` in member packages).

## Decision

Use native **Dart Pub Workspaces** in root `pubspec.yaml` to link all five Dart/Flutter packages (`packages/native_prefetch`, `packages/native_prefetch/example`, `packages/native_prefetch_dio`, `packages/native_prefetch_http`, `packages/native_prefetch_rhttp`) under a single shared `pubspec.lock`. Adapter packages reference `native_prefetch: ^0.1.0` directly with zero `path:` overrides.

## Alternatives Considered

* **Melos + manual `dependency_overrides`:** Rejected for Phase 0 to avoid extra global CLI prerequisites and keep `pubspec.yaml` files publish-ready out of the box. (Melos can still be layered later purely as a release/script runner if needed without changing Pub Workspace resolution.)
* **Per-package independent `pubspec.lock` files with `path: ../native_prefetch`:** Rejected because `path:` dependencies cannot be published to `pub.dev` directly and drift in transitive dependency versions across adapters.

## Consequences

* **Positive:** Single `flutter pub get` at repository root resolves the entire monorepo consistently; adapter `pubspec.yaml` files remain clean and ready for `pub.dev`; zero extra tooling required for contributors or CI.
* **Negative / Trade-offs:** Requires Dart SDK `>= 3.6` (already satisfied by our Dart 3.13+ / Flutter 3.24+ target).
