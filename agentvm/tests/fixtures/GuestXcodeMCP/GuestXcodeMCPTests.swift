import XCTest

final class GuestXcodeMCPTests: XCTestCase {
    func testGuestBuild() {
        XCTAssertEqual("guest Xcode".uppercased(), "GUEST XCODE")
    }
}
