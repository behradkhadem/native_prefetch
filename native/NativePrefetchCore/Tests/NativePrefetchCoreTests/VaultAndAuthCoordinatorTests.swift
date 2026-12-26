import Foundation
import XCTest
@testable import NativePrefetchCore

final class VaultAndAuthCoordinatorTests: XCTestCase {
    private var tempRoot: URL!
    private var keychain: InMemoryKeychainStorage!
    private var vault: NativePrefetchVault!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("npf_vault_tests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        keychain = InMemoryKeychainStorage()
        vault = NativePrefetchVault(storage: keychain)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempRoot)
    }

    func testDekGenerationAndPreFirstUnlockHandling() throws {
        let dek1 = try vault.getOrCreateDek()
        XCTAssertEqual(dek1.count, 32)
        let dek2 = try vault.getOrCreateDek()
        XCTAssertEqual(dek1, dek2)

        keychain.simulatePreFirstUnlock = true
        XCTAssertThrowsError(try vault.getOrCreateDek()) { error in
            XCTAssertEqual(error as? VaultError, .preFirstUnlock)
        }
        keychain.simulatePreFirstUnlock = false

        try vault.clearAll()
        XCTAssertNil(try vault.readDek())
    }

    func test12WaySingleFlightAuthRefreshCoordinator() async throws {
        let gen = try vault.setManagedAuth(
            ManagedAuthState(
                accessToken: "old_access",
                refreshUrl: "https://auth.example.com/oauth/token",
                refreshMethod: "POST",
                refreshBodyTemplateJson: "{\"grant_type\":\"refresh_token\",\"refresh_token\":\"{refresh_token}\"}",
                refreshToken: "old_refresh",
                accessTokenJsonPath: "data.access_token",
                refreshTokenJsonPath: "data.refresh_token"
            )
        )
        XCTAssertEqual(gen, 1)

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() -> Int {
                lock.lock()
                defer { lock.unlock() }
                value += 1
                return value
            }
            var count: Int {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
        }
        let calls = Counter()

        let coordinator = AuthRefreshCoordinator(
            vault: vault,
            lockFileUrl: tempRoot.appendingPathComponent("auth.lock")
        ) { _ in
            _ = calls.increment()
            try await Task.sleep(nanoseconds: 50_000_000)
            let body = Data("{\"data\":{\"access_token\":\"new_access\",\"refresh_token\":\"new_refresh\"}}".utf8)
            return (200, body)
        }

        let snapshots = try await withThrowingTaskGroup(of: AuthSnapshot.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    try await coordinator.refreshAccessToken(expectedGeneration: 1)
                }
            }
            var out: [AuthSnapshot] = []
            for try await snap in group {
                out.append(snap)
            }
            return out
        }

        XCTAssertEqual(calls.count, 1, "12 concurrent 401 callers MUST coalesce into exactly 1 refresh HTTP call")
        XCTAssertEqual(snapshots.count, 12)
        for snap in snapshots {
            XCTAssertEqual(snap.accessToken, "new_access")
            XCTAssertEqual(snap.tokenGeneration, 2)
        }
    }

    func testNseRefreshSkippedByDefault() async throws {
        _ = try vault.setManagedAuth(
            ManagedAuthState(
                accessToken: "old_access",
                refreshUrl: "https://auth.example.com/oauth/token"
            )
        )
        let coordinator = AuthRefreshCoordinator(
            vault: vault,
            lockFileUrl: tempRoot.appendingPathComponent("auth.lock")
        ) { _ in
            XCTFail("Transport must not be invoked when allowInExtension == false")
            return (200, Data())
        }

        do {
            _ = try await coordinator.refreshAccessToken(
                expectedGeneration: 1,
                inExtension: true,
                allowInExtension: false
            )
            XCTFail("Expected skippedInExtension error")
        } catch let err as AuthRefreshError {
            XCTAssertEqual(err, .skippedInExtension)
        }
    }
}
