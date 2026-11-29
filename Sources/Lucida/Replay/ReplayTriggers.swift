import Foundation

/// One recording rule of the project's `replay_trigger_groups` (`GET /v1/config`), the browser SDK's model
/// (sdks/browser/src/replay/groups.ts). On mobile `url_patterns` are regular expressions tested against the screen name.
struct ReplayTriggerGroup: Equatable {
    struct PropCondition: Equatable { var key: String; var op: String; var value: JSONValue? }
    struct EventFilter: Equatable { var event: String; var properties: [PropCondition] }

    var id: String
    var matchAll = false
    var screenPatterns: [String] = []
    var events: [String] = []
    var eventFilters: [EventFilter] = []
    var flagKey: String?
    var flagVariant: String?
    var sampleRate = 1.0
    var minDurationMs = 0

    init(id: String) { self.id = id }

    init?(json o: [String: Any]) {
        guard let id = o["id"] as? String, !id.isEmpty else { return nil }
        self.id = id
        func strings(_ v: Any?) -> [String] { (v as? [Any])?.compactMap { $0 as? String } ?? [] }
        matchAll = (o["match"] as? String) == "all"
        screenPatterns = strings(o["url_patterns"])
        events = strings(o["events"])
        eventFilters = (o["event_filters"] as? [[String: Any]] ?? []).compactMap { f in
            guard let e = f["event"] as? String else { return nil }
            let props = (f["properties"] as? [[String: Any]] ?? []).compactMap { p -> PropCondition? in
                guard let k = p["key"] as? String, let op = p["op"] as? String else { return nil }
                return PropCondition(key: k, op: op, value: Self.json(p["value"]))
            }
            return EventFilter(event: e, properties: props)
        }
        if let f = o["flag"] as? [String: Any], let k = f["key"] as? String { flagKey = k; flagVariant = f["variant"] as? String }
        sampleRate = (o["sample_rate"] as? NSNumber)?.doubleValue ?? 1
        minDurationMs = (o["min_duration_ms"] as? NSNumber)?.intValue ?? 0
    }

    /// JSONSerialization output as a JSONValue (booleans arrive as NSNumber and are told apart by type).
    static func json(_ v: Any?) -> JSONValue? {
        switch v {
        case nil, is NSNull: return nil
        case let n as NSNumber where CFGetTypeID(n) == CFBooleanGetTypeID(): return .bool(n.boolValue)
        case let n as NSNumber: return .number(n.doubleValue)
        case let s as String: return .string(s)
        case let a as [Any]: return .array(a.compactMap { json($0) })
        case let o as [String: Any]: return .object(o.compactMapValues { json($0) })
        default: return nil
        }
    }

    var hasEvents: Bool { !events.isEmpty || !eventFilters.isEmpty }

    func eventHit(_ name: String, _ props: Props) -> Bool {
        if events.contains(name) { return true }
        return eventFilters.contains { f in
            f.event == name && f.properties.allSatisfy { FlagOps.match(op: $0.op, prop: props[$0.key], present: props[$0.key] != nil, want: $0.value, semver: false) }
        }
    }

    func flagHit(_ v: FlagValue?) -> Bool {
        guard let v else { return false }
        if let want = flagVariant { return v == .variant(want) }
        return v.isOn && v != .variant("false")
    }
}

/// 32-bit FNV-1a of the UTF-8 bytes (testdata/replay/sampling.json): the same session and key always land on the same side.
enum ReplaySampling {
    static func fnv1a32(_ s: String) -> UInt32 {
        var h: UInt32 = 0x811c9dc5
        for b in s.utf8 { h = (h ^ UInt32(b)) &* 0x01000193 }
        return h
    }

    static func sampled(_ sessionId: String, key: String, rate: Double) -> Bool { Double(fnv1a32("\(sessionId):\(key)")) / 4294967296 < rate }
}

/// Per-session trigger state: conditions latch once seen; `fired` is the first group whose conditions hold and that is
/// sampled in. Groups are OR-ed, a group's conditions combine by `match`, a group without conditions always holds.
/// Not thread-safe: the recorder calls it under its lock.
final class ReplayTriggers {
    private struct State { var screen = false, event = false, flag = false }
    let groups: [ReplayTriggerGroup]
    private var states: [State]
    private var regexes: [[NSRegularExpression]]
    private(set) var fired: ReplayTriggerGroup?

    init(_ groups: [ReplayTriggerGroup]) {
        self.groups = groups
        states = groups.map { _ in State() }
        regexes = groups.map { g in g.screenPatterns.compactMap { try? NSRegularExpression(pattern: $0) } }
    }

    var isEmpty: Bool { groups.isEmpty }

    /// New session: every condition starts over.
    func reset() { states = groups.map { _ in State() }; fired = nil }

    func screen(_ name: String) {
        let r = NSRange(name.startIndex..., in: name)
        for i in groups.indices where regexes[i].contains(where: { $0.firstMatch(in: name, range: r) != nil }) { states[i].screen = true }
    }

    func event(_ name: String, _ props: Props) {
        for (i, g) in groups.enumerated() where g.eventHit(name, props) { states[i].event = true }
    }

    func flags(_ value: (String) -> FlagValue?) {
        for (i, g) in groups.enumerated() where !states[i].flag {
            if let k = g.flagKey, g.flagHit(value(k)) { states[i].flag = true }
        }
    }

    private func satisfied(_ i: Int) -> Bool {
        let g = groups[i], s = states[i]
        var conds: [Bool] = []
        if !regexes[i].isEmpty { conds.append(s.screen) }
        if g.hasEvents { conds.append(s.event) }
        if g.flagKey != nil { conds.append(s.flag) }
        if conds.isEmpty { return true }
        return g.matchAll ? conds.allSatisfy { $0 } : conds.contains(true)
    }

    /// The fired group, deciding now if none fired yet.
    @discardableResult
    func decide(sessionId: String) -> ReplayTriggerGroup? {
        if fired == nil, let i = groups.indices.first(where: { satisfied($0) && ReplaySampling.sampled(sessionId, key: groups[$0].id, rate: groups[$0].sampleRate) }) {
            fired = groups[i]
        }
        return fired
    }
}
