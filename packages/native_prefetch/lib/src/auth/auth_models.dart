/// Dual-mode authentication and managed OAuth2 vault contracts.
library;

import 'package:meta/meta.dart';

/// Configuration for Mode 2 native-coordinated OAuth2 token refresh.
@immutable
class TokenRefreshConfig {
  const TokenRefreshConfig({
    required this.url,
    required this.method,
    required this.bodyTemplate,
    required this.refreshToken,
    required this.accessTokenJsonPath,
    this.refreshTokenJsonPath,
  });

  final String url;
  final String method;
  final Map<String, Object?> bodyTemplate;
  final String refreshToken;
  final String accessTokenJsonPath;
  final String? refreshTokenJsonPath;
}

/// Managed OAuth2 bearer credentials stored in Keychain / Google Tink vault.
@immutable
class AuthCredentials {
  const AuthCredentials.bearer({
    required this.accessToken,
    this.refreshConfig,
  });

  final String accessToken;
  final TokenRefreshConfig? refreshConfig;
}

/// Snapshot of the current native vault access token and monotonic generation.
@immutable
class AuthSnapshot {
  const AuthSnapshot({
    required this.accessToken,
    required this.tokenGeneration,
  });

  final String? accessToken;
  final int tokenGeneration;
}
