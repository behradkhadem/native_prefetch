import Flutter
import UIKit

/// iOS Flutter plugin entry point for `native_prefetch`.
///
/// Phase 1 binds the generated Pigeon `NativePrefetchHostApi` with stubs.
/// Full pure-Swift `NativePrefetchCore` integration is implemented in Phase 3.
public class NativePrefetchPlugin: NSObject, FlutterPlugin, NativePrefetchHostApi {
  public static func register(with registrar: FlutterPluginRegistrar) {
    let instance = NativePrefetchPlugin()
    NativePrefetchHostApiSetup.setUp(
      binaryMessenger: registrar.messenger(),
      api: instance
    )
  }

  private func notImplementedError(_ method: String) -> NativePrefetchPigeonError {
    return NativePrefetchPigeonError(
      code: "UNIMPLEMENTED",
      message: "iOS native implementation for '\(method)' is scheduled for Phase 3.",
      details: nil
    )
  }

  func attach(
    request: AttachRequest,
    completion: @escaping (Result<AttachResult, Error>) -> Void
  ) {
    completion(.failure(notImplementedError("attach")))
  }

  func configure(
    request: ConfigureRequest,
    completion: @escaping (Result<Void, Error>) -> Void
  ) {
    completion(.failure(notImplementedError("configure")))
  }

  func setDefaultHeaders(
    headers: [String: String],
    completion: @escaping (Result<Void, Error>) -> Void
  ) {
    completion(.failure(notImplementedError("setDefaultHeaders")))
  }

  func setUserScope(
    userScope: String?,
    completion: @escaping (Result<Void, Error>) -> Void
  ) {
    completion(.failure(notImplementedError("setUserScope")))
  }

  func setStaticAuthHeaders(
    headers: [String: String],
    completion: @escaping (Result<Void, Error>) -> Void
  ) {
    completion(.failure(notImplementedError("setStaticAuthHeaders")))
  }

  func setManagedAuth(
    request: ManagedAuthRequest,
    completion: @escaping (Result<Void, Error>) -> Void
  ) {
    completion(.failure(notImplementedError("setManagedAuth")))
  }

  func getAuthSnapshot(
    completion: @escaping (Result<AuthSnapshotMessage, Error>) -> Void
  ) {
    completion(.failure(notImplementedError("getAuthSnapshot")))
  }

  func refreshAccessToken(
    expectedGeneration: Int64,
    completion: @escaping (Result<AuthSnapshotMessage, Error>) -> Void
  ) {
    completion(.failure(notImplementedError("refreshAccessToken")))
  }

  func writeEntry(
    request: WriteEntryRequest,
    completion: @escaping (Result<Void, Error>) -> Void
  ) {
    completion(.failure(notImplementedError("writeEntry")))
  }

  func clearAll(completion: @escaping (Result<Void, Error>) -> Void) {
    completion(.failure(notImplementedError("clearAll")))
  }

  func getStats(
    completion: @escaping (Result<PrefetchStatsMessage, Error>) -> Void
  ) {
    completion(.failure(notImplementedError("getStats")))
  }

  func getRecentLogs(
    limit: Int64,
    completion: @escaping (Result<[PrefetchLogEntryMessage], Error>) -> Void
  ) {
    completion(.failure(notImplementedError("getRecentLogs")))
  }

  func triggerManualPrefetch(
    endpointId: String,
    params: [String: String],
    completion: @escaping (Result<PrefetchTriggerResultMessage, Error>) -> Void
  ) {
    completion(.failure(notImplementedError("triggerManualPrefetch")))
  }
}
