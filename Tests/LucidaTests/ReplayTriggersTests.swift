import XCTest
@testable import Lucida

/// testdata/replay/trigger_groups.json, the same vectors the browser SDK runs.
final class ReplayTriggersTests: XCTestCase {
    static let dir = ProcessInfo.processInfo.environment["LUCIDA_TESTDATA"].map { URL(fileURLWithPath: $0).appendingPathComponent("replay") }
        ?? URL(fileURLWithPath: #filePath)  // Tests/LucidaTests/<this file>
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("testdata/replay")

    private func flagValue(_ v: Any?) -> FlagValue? {
        switch ReplayTriggerGroup.json(v) {
        case .bool(let b): return .bool(b)
        case .string(let s): return .variant(s)
        default: return nil
        }
    }

    func testSharedVectors() throws {
        let data = try Data(contentsOf: Self.dir.appendingPathComponent("trigger_groups.json"))
        let cases = try XCTUnwrap((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["cases"] as? [[String: Any]])
        XCTAssertFalse(cases.isEmpty)
        for c in cases {
            let name = c["name"] as? String ?? "?"
            let groups = (c["groups"] as? [[String: Any]] ?? []).compactMap(ReplayTriggerGroup.init(json:))
            let t = ReplayTriggers(groups)
            for s in c["steps"] as? [[String: Any]] ?? [] {
                if let screen = s["screen"] as? String { t.screen(screen) }
                if let e = s["event"] as? String {
                    let props = (ReplayTriggerGroup.json(s["properties"] ?? [String: Any]())?.objectValue) ?? [:]
                    t.event(e, props)
                }
                if let f = s["flags"] as? [String: Any] { t.flags { self.flagValue(f[$0]) } }
            }
            let fired = t.decide(sessionId: c["session_id"] as? String ?? "")
            XCTAssertEqual(fired?.id, c["fired"] as? String, name)
            if let ms = c["min_duration_ms"] as? Int { XCTAssertEqual(fired?.minDurationMs, ms, name) }
        }
    }

    func testSamplingMatchesTheSharedHash() {
        XCTAssertEqual(ReplaySampling.fnv1a32("foobar"), 0xbf9cf968)
        XCTAssertEqual(ReplaySampling.fnv1a32("0190a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b:checkout"), 582717382)
    }

    func testRemoteConfigParsesTriggerGroups() throws {
        let json = #"{"replay_trigger_groups":[{"id":"co","match":"all","events":["checkout_failed"],"url_patterns":["^Cart"],"flag":{"key":"x","variant":"b"},"sample_rate":0.5,"min_duration_ms":2000},{"name":"no id"}]}"#
        let rc = try XCTUnwrap(RemoteReplayConfig(json: Data(json.utf8)))
        XCTAssertEqual(rc.triggerGroups.count, 1)
        let g = rc.triggerGroups[0]
        XCTAssertEqual(g.id, "co")
        XCTAssertTrue(g.matchAll)
        XCTAssertEqual(g.screenPatterns, ["^Cart"])
        XCTAssertEqual(g.flagVariant, "b")
        XCTAssertEqual(g.sampleRate, 0.5)
        XCTAssertEqual(g.minDurationMs, 2000)
    }

    func testANewSessionStartsOver() {
        let t = ReplayTriggers([ReplayTriggerGroup(json: ["id": "co", "events": ["checkout_failed"]])!])
        t.event("checkout_failed", [:])
        XCTAssertEqual(t.decide(sessionId: "s-1")?.id, "co")
        t.reset()
        XCTAssertNil(t.decide(sessionId: "s-2"))
    }
}
