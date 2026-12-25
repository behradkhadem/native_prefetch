import XCTest
@testable import NativePrefetchCore

final class NativePrefetchCoreTests: XCTestCase {
    func testFormatConstants() {
        XCTAssertEqual(NativePrefetchCoreVersion.npfMagic, "NPF1")
        XCTAssertEqual(NativePrefetchCoreVersion.maxMetadataBytes, 65_536)
    }
}
