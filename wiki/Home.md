# `native_prefetch` Wiki

Welcome to the official documentation for **`native_prefetch`** — zero-engine native background HTTP prefetching and lock-free atomic `.npf` (`NPF1`) shared disk caching for Flutter (iOS 15+ and Android API 24+).

> **Tip for GitHub Wiki:** Every file in `wiki/` uses GitHub Wiki-compatible filenames and links (`_Sidebar.md`, `Home.md`, etc.) so you can either browse them directly in the repository or push `wiki/` straight to your `<repo>.wiki.git` remote.

---

## Navigation

### Getting Started & Platform Setup
1. **[Getting Started](Getting-Started.md)** — Installation, two-phase `attach()` / `configure()` startup, endpoint declarations, and push payloads.
2. **[iOS Setup Guide](iOS-Setup-Guide.md)** — App Groups, Keychain Access Groups, `Info.plist`, `UNNotificationServiceExtension` with `NativePrefetchCore` (zero `Flutter.framework`), silent push, and `BGAppRefreshTask`.
3. **[Android Setup Guide](Android-Setup-Guide.md)** — `NativePrefetchFcmReceiver` (Mode A vs Mode B with `firebase_messaging`), expedited `WorkManager`, Google Tink + Keystore vault, and ProGuard/R8.

### Usage, Adapters & Security
4. **[HTTP Adapters & Policies](HTTP-Adapters.md)** — Drop-in integration for `dio`, `package:http`, and `rhttp`; `PrefetchPolicy` modes; `Vary` headers; and `writeThroughOnNetwork`.
5. **[Authentication & Security](Authentication-and-Security.md)** — Mode 1 (passive headers), Mode 2 (native OAuth2 `AuthRefreshCoordinator`), native Swift/Kotlin hooks, AES-256-GCM AEAD encryption at rest, SSRF/allowlist rules, and PII-redacted logs.

### Deep Dive, Tooling & AI Agents
6. **[Architecture & Internals](Architecture-and-Internals.md)** — Zero-engine design, `NPF1` binary wire format, lock-free atomic dropbox, split retention, RFC 8785 JCS + UTF-8 canonicalization, `304 Not Modified`, and bounded FIFO eviction.
7. **[CLI, Inspector & Troubleshooting](CLI-Inspector-and-Troubleshooting.md)** — `dart run native_prefetch:doctor`, `NativePrefetchInspectorSheet`, benchmarks, and diagnosing common issues.
8. **[AI Agent Integration Guide](AI-Agent-Integration-Guide.md)** — Structured, copy-paste-ready reference specifically for AI coding agents (Claude Code, Cursor, Windsurf, Copilot, Antigravity, Gemini CLI) integrating `native_prefetch` into a Flutter app.

---

## Reference Documents (In-Repo)

* [Root README](../README.md)
* [LLM Index (`llms.txt`)](../llms.txt)
* [Normative Engineering Specification (`docs/SPEC.md`)](../docs/SPEC.md)
* [Product & Architecture PRD (`docs/prd.md`)](../docs/prd.md)
* [Architecture Decision Records (`docs/adr/`)](../docs/adr/README.md)
* [Engineering Harness & Verification Log (`docs/harness.md`)](../docs/harness.md)
