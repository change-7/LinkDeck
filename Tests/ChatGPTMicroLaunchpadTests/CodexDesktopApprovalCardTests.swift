import XCTest
@testable import ChatGPTMicroLaunchpad

final class CodexDesktopApprovalCardTests: XCTestCase {
    func testRecognizesVisibleAppAndConnectorApprovalChoices() {
        XCTAssertTrue(CodexDesktopApprovalCard.isApproval(
            text: ["Allow ChatGPT to use Safari?"],
            buttons: ["Deny", "Allow this conversation", "Always allow"]
        ))
        XCTAssertTrue(CodexDesktopApprovalCard.isApproval(
            text: ["ChatGPT가 Safari를 사용하도록 허용하시겠습니까?"],
            buttons: ["거부", "이 대화에서 허용"]
        ))
        XCTAssertTrue(CodexDesktopApprovalCard.isApproval(
            text: ["Allow GitHub to run Create issue tool?"],
            buttons: ["Deny", "Allow"]
        ))
        XCTAssertFalse(CodexDesktopApprovalCard.isApproval(
            text: ["Allow ChatGPT to use Safari?"],
            buttons: ["Copy", "Change model"]
        ))
        XCTAssertFalse(CodexDesktopApprovalCard.isApproval(
            text: ["Automatically reviewing tool call"],
            buttons: ["Deny", "Allow"]
        ))
        XCTAssertFalse(CodexDesktopApprovalCard.isApproval(
            text: ["Allow ChatGPT to use Safari?"],
            buttons: ["Allow this conversation"]
        ))
    }
}
