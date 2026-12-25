/// Zero-engine native background HTTP prefetching and atomic shared disk
/// caching for Flutter.
library;

import 'native_prefetch_platform_interface.dart';
import 'src/policy/prefetch_policy.dart';

export 'src/auth/auth_models.dart';
export 'src/cache/npf_format.dart';
export 'src/manifest/prefetch_manifest.dart';
export 'src/policy/prefetch_policy.dart';
export 'src/ui/inspector_sheet.dart';

/// Main entry point for configuring and interacting with `native_prefetch`.
class NativePrefetch {
  /// Header name used to pass a per-request [PrefetchPolicy] override.
  static const String policyHeader = NativePrefetchHeaders.policyHeader;

  /// Returns the host platform version from the scaffolded platform channel.
  ///
  /// Will be superseded by the typed Pigeon API in Phase 1.
  Future<String?> getPlatformVersion() {
    return NativePrefetchPlatform.instance.getPlatformVersion();
  }
}
