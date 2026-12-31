import Foundation
import Testing
@testable import AgentMonitorCore

private let gb: UInt64 = 1 << 30
private let claude = "/Users/me/.local/share/claude/versions/2.1.0/claude"
private let id = "200@1"

/// One Claude session whose build uses `cpu` and `mem`.
private func snap(cpu: Double = 0, mem: UInt64 = 0) -> Snapshot {
    Attribution.snapshot([
        Proc(pid: 200, ppid: 100, started: 1, command: claude),
        Proc(pid: 210, ppid: 200, started: 2, command: "cargo build", cpu: cpu, memory: mem),
    ])
}

private let settings = GuardrailSettings(enabled: true, cpu: 300, memory: 4 * gb, seconds: 10)
private let none = Guardrail.Change()

/// Feeds a constant load every 2 s over `times` and returns only the changes, with their times.
private func run(_ g: inout Guardrail, _ times: ClosedRange<Double>, cpu: Double = 0, mem: UInt64 = 0,
                 settings: GuardrailSettings = settings, throttled: Set<String> = []) -> [Double: Guardrail.Change] {
    var changes: [Double: Guardrail.Change] = [:]
    for t in stride(from: times.lowerBound, through: times.upperBound, by: 2) {
        let c = g.update(snap(cpu: cpu, mem: mem), settings: settings, throttled: throttled, now: t)
        if c != none { changes[t] = c }
    }
    return changes
}

@Test func guardrailsAreOffByDefault() {
    #expect(!GuardrailSettings().enabled)
    var g = Guardrail()
    #expect(run(&g, 0...600, cpu: 2000, mem: 100 * gb, settings: GuardrailSettings()).isEmpty)
}

@Test func briefSpikesDoNotTrigger() {
    var g = Guardrail()
    for start in stride(from: 0.0, to: 200, by: 12) {
        #expect(run(&g, start...(start + 8), cpu: 900).isEmpty)
        #expect(run(&g, (start + 10)...(start + 10), cpu: 10).isEmpty, "one quiet sample restarts the clock")
    }
    #expect(g.engaged.isEmpty)
}

@Test func sustainedCPUTriggersOnce() {
    var g = Guardrail()
    // Exactly 10 s is not yet more than 10 s.
    #expect(run(&g, 0...600, cpu: 301) == [12: .init(engaged: [id])])
    #expect(g.engaged == [id: .cpu])
}

@Test func usageAtTheLimitDoesNotTrigger() {
    var g = Guardrail()
    #expect(run(&g, 0...60, cpu: 300, mem: 4 * gb).isEmpty)
}

@Test func sustainedMemoryTriggers() {
    var g = Guardrail()
    #expect(run(&g, 0...60, mem: 5 * gb) == [12: .init(engaged: [id])])
    #expect(g.engaged == [id: .memory])
}

@Test func eachLimitIsTimedSeparately() {
    var g = Guardrail()
    #expect(run(&g, 0...8, cpu: 900).isEmpty)
    #expect(run(&g, 10...20, mem: 5 * gb).isEmpty, "neither limit was broken for 10 s")
}

@Test func limitsSetToNilAreIgnored() {
    var g = Guardrail()
    let memoryOnly = GuardrailSettings(enabled: true, cpu: nil, memory: 4 * gb, seconds: 10)
    #expect(run(&g, 0...60, cpu: 5000, settings: memoryOnly).isEmpty)
}

@Test func sustainedRecoveryReleasesAndRearms() {
    var g = Guardrail()
    _ = run(&g, 0...20, cpu: 900)
    #expect(run(&g, 22...30, cpu: 50).isEmpty, "a brief dip does not release")
    #expect(run(&g, 32...40, cpu: 900).isEmpty, "nor does the next spike trigger again")
    #expect(run(&g, 42...100, cpu: 50) == [54: .init(released: [id])])
    #expect(g.engaged.isEmpty)
    #expect(run(&g, 102...140, cpu: 900) == [114: .init(engaged: [id])], "a full new run is needed")
}

@Test func turningGuardrailsOffReleasesEverything() {
    var g = Guardrail()
    _ = run(&g, 0...20, cpu: 900)
    #expect(run(&g, 22...60, cpu: 900, settings: GuardrailSettings()) == [22: .init(released: [id])])
}

@Test func dismissedSessionsAreLeftAloneUntilTheyRecover() {
    var g = Guardrail()
    _ = run(&g, 0...20, cpu: 900)
    g.dismiss(id)
    #expect(run(&g, 22...100, cpu: 900).isEmpty)
    #expect(run(&g, 102...140, cpu: 0).isEmpty, "nothing to release")
    #expect(run(&g, 142...180, cpu: 900) == [154: .init(engaged: [id])])
}

@Test func sessionsTheUserThrottledAreNeverTakenOver() {
    var g = Guardrail()
    #expect(run(&g, 0...60, cpu: 900, throttled: [id]).isEmpty)
    #expect(run(&g, 62...120, cpu: 0, throttled: [id]).isEmpty)
}

@Test func closedSessionsAreForgotten() {
    var g = Guardrail()
    _ = run(&g, 0...20, cpu: 900)
    #expect(g.update(Attribution.snapshot([]), settings: settings, now: 22) == none)
    #expect(g.engaged.isEmpty)
    #expect(run(&g, 24...34, cpu: 900).isEmpty)
}

@Test func reportsShowAutoThrottledSessions() throws {
    let status = GuardrailStatus(enabled: true, sessions: [id: .cpu, "gone@1": .memory])
    func report(_ status: GuardrailStatus) throws -> (guardrails: [String: Any], session: [String: Any]) {
        let json = JSONReport.render(snap(cpu: 900), pretty: false, guardrails: status)
        let root = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let agents = try #require(root["agents"] as? [[String: Any]])
        return (try #require(root["guardrails"] as? [String: Any]),
                try #require((agents.first?["sessions"] as? [[String: Any]])?.first))
    }
    let on = try report(status)
    #expect(on.guardrails["enabled"] as? Bool == true)
    #expect(on.guardrails["auto_throttled"] as? Int == 1, "only live sessions count")
    #expect(on.session["auto_throttled"] as? Bool == true)
    #expect(on.session["auto_throttle_reason"] as? String == "cpu")

    let off = try report(.off)
    #expect(off.guardrails["enabled"] as? Bool == false)
    #expect(off.session["auto_throttled"] as? Bool == false)
    #expect(off.session["auto_throttle_reason"] == nil)

    #expect(TextReport.render(snap(cpu: 900), guardrails: status).contains("[auto-throttled: cpu]"))
    #expect(!TextReport.render(snap(cpu: 900)).contains("auto-throttled"))
}

@Test func savedStatusCountsOnlyWhileItsAppIsRunning() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("AgentMonitor/guardrails.json")
    #expect(GuardrailStatus.current(at: file, isAlive: { _ in true }) == .off, "no file yet")

    let app = ProcID(pid: 42, started: 1_700_000_000.123456)
    let status = GuardrailStatus(enabled: true, sessions: [id: .memory], owner: app)
    try status.save(to: file)
    #expect(GuardrailStatus.current(at: file, isAlive: { $0 == app }) == status)
    #expect(GuardrailStatus.current(at: file, isAlive: { _ in false }) == .off)
    #expect(GuardrailStatus.saved(at: file) == status, "still readable, to clean up after a crash")
}
