import Flutter
import NativePrefetchCore
import UIKit

/// iOS Flutter plugin entry point for `native_prefetch`.
///
/// Binds all 13 Pigeon `NativePrefetchHostApi` methods to `NativePrefetchCore`.
/// All foreground writes into the iOS App Group container are wrapped in
/// `UIApplication.shared.beginBackgroundTask(withName:expirationHandler:)`
/// here in the main Runner plugin target to prevent `0xdead10cc` termination
/// while keeping `NativePrefetchCore` 100% `APPLICATION_EXTENSION_API_ONLY`-safe.
public class NativePrefetchPlugin: NSObject, FlutterPlugin, NativePrefetchHostApi {
  private let ioQueue = DispatchQueue(label: "dev.nativeprefetch.plugin.io", qos: .userInitiated)
  private let runtimeLock = NSLock()
  private var runtime: NativePrefetchRuntime?

  public static func register(with registrar: FlutterPluginRegistrar) {
    let instance = NativePrefetchPlugin()
    NativePrefetchHostApiSetup.setUp(
      binaryMessenger: registrar.messenger(),
      api: instance
    )
  }

  // MARK: - Runtime & Suspension-Safe Write Helpers

  private func getOrCreateDefaultRuntime() throws -> NativePrefetchRuntime {
    runtimeLock.lock()
    if let existing = runtime {
      runtimeLock.unlock()
      return existing
    }
    runtimeLock.unlock()

    let fm = FileManager.default
    let appSupport = try fm.url(
      for: .applicationSupportDirectory,
      in: .userDomainMask,
      appropriateFor: nil,
      create: true
    ).appendingPathComponent("native_prefetch", isDirectory: true)
    let caches = try fm.url(
      for: .cachesDirectory,
      in: .userDomainMask,
      appropriateFor: nil,
      create: true
    ).appendingPathComponent("native_prefetch", isDirectory: true)

    let store = NpfDiskStore(configRoot: appSupport, cacheRoot: caches)
    try store.ensureDirectories()
    let rt = NativePrefetchRuntime(diskStore: store, vault: NativePrefetchVault(accessGroup: nil))

    runtimeLock.lock()
    runtime = rt
    runtimeLock.unlock()
    return rt
  }

  private func runIo<T>(
    completion: @escaping (Result<T, Error>) -> Void,
    work: @escaping () throws -> T
  ) {
    ioQueue.async {
      let result: Result<T, Error>
      do {
        result = .success(try work())
      } catch let err as NativePrefetchPigeonError {
        result = .failure(err)
      } catch {
        result = .failure(
          NativePrefetchPigeonError(
            code: "NATIVE_ERROR",
            message: error.localizedDescription,
            details: nil
          )
        )
      }
      DispatchQueue.main.async {
        completion(result)
      }
    }
  }

  /// Wraps foreground App Group container writes in `UIApplication.shared.beginBackgroundTask`
  /// to eliminate iOS `0xdead10cc` suspension crashes (`docs/SPEC.md` §1.2 invariant #4).
  private func runGuardedWrite<T>(
    taskName: String,
    completion: @escaping (Result<T, Error>) -> Void,
    work: @escaping () throws -> T
  ) {
    let startAndRun = {
      var bgTaskId: UIBackgroundTaskIdentifier = .invalid
      bgTaskId = UIApplication.shared.beginBackgroundTask(withName: taskName) {
        if bgTaskId != .invalid {
          UIApplication.shared.endBackgroundTask(bgTaskId)
          bgTaskId = .invalid
        }
      }

      self.ioQueue.async {
        let result: Result<T, Error>
        do {
          result = .success(try work())
        } catch let err as NativePrefetchPigeonError {
          result = .failure(err)
        } catch {
          result = .failure(
            NativePrefetchPigeonError(
              code: "NATIVE_ERROR",
              message: error.localizedDescription,
              details: nil
            )
          )
        }

        DispatchQueue.main.async {
          if bgTaskId != .invalid {
            UIApplication.shared.endBackgroundTask(bgTaskId)
            bgTaskId = .invalid
          }
          completion(result)
        }
      }
    }

    if Thread.isMainThread {
      startAndRun()
    } else {
      DispatchQueue.main.async(execute: startAndRun)
    }
  }

  // MARK: - NativePrefetchHostApi (13 Pigeon Methods)

  func attach(
    request: AttachRequest,
    completion: @escaping (Result<AttachResult, Error>) -> Void
  ) {
    runIo(completion: completion) {
      let rt: NativePrefetchRuntime
      if let groupId = request.iosAppGroupId, !groupId.isEmpty {
        rt = try NativePrefetchRuntime.shared(
          appGroupId: groupId,
          keychainAccessGroup: request.iosKeychainAccessGroup
        )
      } else {
        rt = try self.getOrCreateDefaultRuntime()
      }

      self.runtimeLock.lock()
      self.runtime = rt
      self.runtimeLock.unlock()

      try rt.diskStore.ensureDirectories()

      var dekTypedData: FlutterStandardTypedData? = nil
      if request.encryptBodiesAtRest {
        do {
          let dek = try rt.vault.getOrCreateDek()
          dekTypedData = FlutterStandardTypedData(bytes: dek)
        } catch VaultError.preFirstUnlock {
          dekTypedData = nil
        }
      }

      return AttachResult(
        cacheDirPath: rt.diskStore.cacheRoot.path,
        configDirPath: rt.diskStore.configRoot.path,
        unwrappedDekBytes: dekTypedData
      )
    }
  }

  func configure(
    request: ConfigureRequest,
    completion: @escaping (Result<Void, Error>) -> Void
  ) {
    runGuardedWrite(taskName: "dev.nativeprefetch.configure", completion: completion) {
      let rt = try self.getOrCreateDefaultRuntime()
      let changed = try rt.diskStore.writeManifestIfChanged(
        manifestJson: request.manifestJson,
        manifestSha256: request.manifestSha256
      )
      if changed {
        NativePrefetchBackground.schedulePeriodicRefreshIfNeeded(
          manifest: rt.diskStore.readManifest()
        )
      }
    }
  }

  func setDefaultHeaders(
    headers: [String: String],
    completion: @escaping (Result<Void, Error>) -> Void
  ) {
    runGuardedWrite(taskName: "dev.nativeprefetch.setDefaultHeaders", completion: completion) {
      let rt = try self.getOrCreateDefaultRuntime()
      try rt.diskStore.writeRuntimeHeaders(headers)
    }
  }

  func setUserScope(
    userScope: String?,
    completion: @escaping (Result<Void, Error>) -> Void
  ) {
    runGuardedWrite(taskName: "dev.nativeprefetch.setUserScope", completion: completion) {
      let rt = try self.getOrCreateDefaultRuntime()
      try rt.diskStore.updateUserScope(userScope)
    }
  }

  func setStaticAuthHeaders(
    headers: [String: String],
    completion: @escaping (Result<Void, Error>) -> Void
  ) {
    runIo(completion: completion) {
      let rt = try self.getOrCreateDefaultRuntime()
      try rt.vault.setStaticAuthHeaders(headers)
    }
  }

  func setManagedAuth(
    request: ManagedAuthRequest,
    completion: @escaping (Result<Void, Error>) -> Void
  ) {
    runIo(completion: completion) {
      let rt = try self.getOrCreateDefaultRuntime()
      try rt.vault.setManagedAuth(
        ManagedAuthState(
          accessToken: request.accessToken,
          refreshUrl: request.refreshUrl,
          refreshMethod: request.refreshMethod ?? "POST",
          refreshBodyTemplateJson: request.refreshBodyTemplateJson,
          refreshToken: request.refreshToken,
          accessTokenJsonPath: request.accessTokenJsonPath ?? "access_token",
          refreshTokenJsonPath: request.refreshTokenJsonPath ?? "refresh_token"
        )
      )
    }
  }

  func getAuthSnapshot(
    completion: @escaping (Result<AuthSnapshotMessage, Error>) -> Void
  ) {
    runIo(completion: completion) {
      let rt = try self.getOrCreateDefaultRuntime()
      let snap = try rt.vault.getAuthSnapshot()
      return AuthSnapshotMessage(
        accessToken: snap.accessToken,
        tokenGeneration: snap.tokenGeneration
      )
    }
  }

  func refreshAccessToken(
    expectedGeneration: Int64,
    completion: @escaping (Result<AuthSnapshotMessage, Error>) -> Void
  ) {
    Task {
      let result: Result<AuthSnapshotMessage, Error>
      do {
        let rt = try self.getOrCreateDefaultRuntime()
        let snap = try await rt.authCoordinator.refreshAccessToken(
          expectedGeneration: expectedGeneration,
          inExtension: false,
          allowInExtension: false
        )
        result = .success(
          AuthSnapshotMessage(
            accessToken: snap.accessToken,
            tokenGeneration: snap.tokenGeneration
          )
        )
      } catch {
        result = .failure(
          NativePrefetchPigeonError(
            code: "AUTH_REFRESH_ERROR",
            message: error.localizedDescription,
            details: nil
          )
        )
      }
      DispatchQueue.main.async {
        completion(result)
      }
    }
  }

  func writeEntry(
    request: WriteEntryRequest,
    completion: @escaping (Result<Void, Error>) -> Void
  ) {
    runGuardedWrite(taskName: "dev.nativeprefetch.writeEntry", completion: completion) {
      let rt = try self.getOrCreateDefaultRuntime()
      let manifest = rt.diskStore.readManifest()
      let encrypt = manifest?.config.encryptBodiesAtRest ?? true
      let maxMb = manifest?.config.maxCacheSizeMb ?? 50
      let dek = encrypt ? try rt.vault.getOrCreateDek() : nil
      try rt.diskStore.writeEntryRawMetadata(
        cacheKey: request.cacheKey,
        endpointId: request.endpointId,
        metadataJson: request.metadataJson,
        body: request.bodyBytes.data,
        dek: dek,
        maxCacheSizeMb: maxMb
      )
    }
  }

  func clearAll(completion: @escaping (Result<Void, Error>) -> Void) {
    runGuardedWrite(taskName: "dev.nativeprefetch.clearAll", completion: completion) {
      let rt = try self.getOrCreateDefaultRuntime()
      NativePrefetchBackground.cancelPeriodicRefresh()
      try rt.vault.clearAll()
      rt.diskStore.clearCacheAndBackoff()
    }
  }

  func getStats(
    completion: @escaping (Result<PrefetchStatsMessage, Error>) -> Void
  ) {
    runIo(completion: completion) {
      let rt = try self.getOrCreateDefaultRuntime()
      let stats = rt.diskStore.getStats()
      return PrefetchStatsMessage(
        entryCount: stats.entryCount,
        totalCacheBytes: stats.totalCacheBytes,
        backoffHostCount: stats.backoffHostCount,
        lastPrefetchTimestampMs: stats.lastPrefetchTimestampMs
      )
    }
  }

  func getRecentLogs(
    limit: Int64,
    completion: @escaping (Result<[PrefetchLogEntryMessage], Error>) -> Void
  ) {
    runIo(completion: completion) {
      let rt = try self.getOrCreateDefaultRuntime()
      return rt.diskStore.readRecentLogs(limit: Int(limit)).map { rec in
        PrefetchLogEntryMessage(
          timestampMs: rec.timestampMs,
          endpointId: rec.endpointId,
          urlTemplateRedacted: rec.urlTemplateRedacted,
          statusCode: rec.statusCode.map { Int64($0) },
          latencyMs: rec.latencyMs,
          bodyBytes: rec.bodyBytes,
          source: rec.source,
          outcome: rec.outcome,
          errorCode: rec.errorCode
        )
      }
    }
  }

  func triggerManualPrefetch(
    endpointId: String,
    params: [String: String],
    completion: @escaping (Result<PrefetchTriggerResultMessage, Error>) -> Void
  ) {
    Task {
      let result: Result<PrefetchTriggerResultMessage, Error>
      do {
        let rt = try self.getOrCreateDefaultRuntime()
        let res = await rt.engine.prefetchEndpoint(
          endpointId: endpointId,
          params: params,
          source: "foreground",
          inExtension: false
        )
        result = .success(
          PrefetchTriggerResultMessage(
            endpointId: res.endpointId,
            outcome: res.outcome,
            statusCode: res.statusCode.map { Int64($0) },
            errorCode: res.errorCode,
            latencyMs: res.latencyMs,
            bodyBytes: res.bodyBytes
          )
        )
      } catch {
        result = .failure(
          NativePrefetchPigeonError(
            code: "NATIVE_ERROR",
            message: error.localizedDescription,
            details: nil
          )
        )
      }
      DispatchQueue.main.async {
        completion(result)
      }
    }
  }
}
