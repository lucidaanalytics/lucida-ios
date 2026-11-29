import XCTest
@testable import Lucida

final class ReplayTelemetryTests: XCTestCase {
    func testNetworkEntryStripsQueryValuesUserInfoAndFragment() throws {
        let url = try XCTUnwrap(URL(string: "https://bob:pw@api.shop.test/v2/orders?token=abc&page=2#frag"))
        let e = ReplayTelemetry.network(method: "post", url: url, status: 201, startMs: 1000, durationMs: 42)
        XCTAssertEqual(e.objectValue?["url"], "https://api.shop.test/v2/orders?token=&page=")
        XCTAssertEqual(e.objectValue?["method"], "POST")
        XCTAssertEqual(e.objectValue?["status"], .number(201))
        XCTAssertEqual(e.objectValue?["duration"], .number(42))
        XCTAssertNil(e.objectValue?["headers"])
        XCTAssertEqual(ReplayTelemetry.network(method: "GET", url: url, status: 0, startMs: 5, durationMs: -3).objectValue?["duration"], .number(0))
    }

    func testConsoleEntryMasksAndCaps() {
        XCTAssertEqual(ReplayTelemetry.console(level: "log", line: "card 4242", masked: true).objectValue?["args"], .array(["[masked]"]))
        let long = String(repeating: "x", count: 5000)
        let args = ReplayTelemetry.console(level: "error", line: long, masked: false).objectValue?["args"]?.arrayValue
        XCTAssertEqual(args?.first?.stringValue?.count, ReplayTelemetry.maxLogBytes)
    }

    func testCustomEventShape() {
        let e = RRWebWireframe.custom("network", ["status": 200], at: 7)
        XCTAssertEqual(e.objectValue?["type"], .number(5))
        XCTAssertEqual(e.objectValue?["data"]?.objectValue?["tag"], "network")
    }
}
