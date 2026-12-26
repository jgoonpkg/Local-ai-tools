import XCTest

@testable import LocalAI

final class LongestAnswerTests: XCTestCase {
    func testAutomaticKeepsTheDefault() {
        XCTAssertEqual(mlxMaxTokens(choice: "auto", contextSize: "24576"), 6144)
        XCTAssertNil(mlxMaxTokens(choice: "auto", contextSize: "8191"))
    }

    func testChoiceLeavesRoomForTheQuestion() {
        XCTAssertEqual(mlxMaxTokens(choice: "2048", contextSize: "24576"), 2048)
        XCTAssertEqual(mlxMaxTokens(choice: "8192", contextSize: " 24576 "), 8192)
        XCTAssertEqual(mlxMaxTokens(choice: "8192", contextSize: "8192"), 4096)
        XCTAssertEqual(mlxMaxTokens(choice: "4096", contextSize: ""), 4096)
    }

    func testUnusableChoiceFallsBackToAutomatic() {
        for choice in ["", "long", "0", "-5"] {
            XCTAssertEqual(mlxMaxTokens(choice: choice, contextSize: "24576"), 6144)
        }
    }

    func testPresetSavedBeforeThisSettingStillLoads() throws {
        let old = """
            {"mainModel":"m","mainPort":"8080","mainKVSize":"24576","kvBits":"4","thinkingBudget":"1024","apcEnabled":true,
            "mainExtraFlags":"","routerEnabled":false,"routerModel":"","routerPort":"8081","routerKVSize":"8192","routerExtraFlags":"",
            "embedEnabled":false,"embedModel":"","embedPort":"8082","embedExtraFlags":"","allowLAN":false}
            """
        XCTAssertNil(try JSONDecoder().decode(StackProfile.self, from: Data(old.utf8)).maxTokens)
    }
}
