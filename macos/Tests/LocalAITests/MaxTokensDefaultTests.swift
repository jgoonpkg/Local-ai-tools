import XCTest

@testable import LocalAI

final class MaxTokensDefaultTests: XCTestCase {
    func testEmptyAndNotANumberUseMax() {
        XCTAssertEqual(mlxMaxTokensDefault(contextSize: ""), 8192)
        XCTAssertEqual(mlxMaxTokensDefault(contextSize: "abc"), 8192)
    }

    func testTinyContextLeavesUnset() {
        XCTAssertNil(mlxMaxTokensDefault(contextSize: "0"))
        XCTAssertNil(mlxMaxTokensDefault(contextSize: "1000"))
        XCTAssertNil(mlxMaxTokensDefault(contextSize: "8191"))
    }

    func testQuarterOfContextWithinBounds() {
        XCTAssertEqual(mlxMaxTokensDefault(contextSize: "8192"), 2048)
        XCTAssertEqual(mlxMaxTokensDefault(contextSize: " 24576 "), 6144)
        XCTAssertEqual(mlxMaxTokensDefault(contextSize: "32768"), 8192)
    }

    func testHugeContextCapsAtMax() {
        XCTAssertEqual(mlxMaxTokensDefault(contextSize: "999999999"), 8192)
    }
}
