/// Pigeon API schema placeholder for `native_prefetch`.
///
/// Phase 1 will define the `@HostApi()` methods for:
/// - `attach()` (fast critical-path IPC returning cache/config paths + optional DEK)
/// - `configure()` (guarded atomic `manifest.json` write + OS schedule registration)
/// - `setDefaultHeaders()` (guarded atomic `runtime_headers.json` write)
/// - `setStaticAuthHeaders()` / `setManagedAuth()` / `getAuthSnapshot()` / `refreshAccessToken()`
/// - `writeEntry()` (guarded foreground write-through helper)
/// - `clearAll()` / `getStats()` / `getRecentLogs()`
library;
