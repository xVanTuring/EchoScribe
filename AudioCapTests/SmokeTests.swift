import XCTest
@testable import AudioCap

final class SmokeTests: XCTestCase {
    func testCanImportAppModule() {
        XCTAssertEqual(TranscriptionMode.realtime.rawValue, "realtime")
    }
}
