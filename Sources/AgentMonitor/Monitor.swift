import AgentMonitorCore
import AppKit
import Observation

/// Owns the sampler. An actor so sampling (hundreds of syscalls) stays off the main thread.
actor Engine {
    private let sampler = DarwinSampler()

    func snapshot() -> Snapshot {
        Attribution.snapshot(sampler.sample(), cwd: sampler.workingDirectory, ports: sampler.listeningPorts)
    }

    func members(of id: String) -> [Proc] {
        Attribution.snapshot(sampler.sample()).sessions.first { $0.id == id }?.procs ?? []
    }

    func pause(_ id: String) -> [ProcID] {
        Control.pause { members(of: id) }
    }
}

@MainActor @Observable
final class Monitor {
    static let interval: Duration = .seconds(2)
    /// 90 samples at 2 s: the sparklines cover the last three minutes.
    static let historyLength = 90

    private(set) var snapshot = Snapshot.empty
    private(set) var history: [String: [Double]] = [:]
    private(set) var throttled: Set<String> = []
    private(set) var paused: [String: [ProcID]] = [:]
    private(set) var orphans: [Orphan] = []
    private var orphanTracker = OrphanTracker()

    private(set) var guardrail = Guardrail()
    var guardrailSettings = GuardrailSettings.load() {
        didSet { guardrailSettings.store() }
    }
    /// Only the running app enforces guardrails; `--snapshot` just draws the menu.
    private var enforcesGuardrails = false
    private var savedStatus: GuardrailStatus?
    /// Sessions left auto-throttled by a previous run that crashed or was killed.
    private var leftovers: Set<String> = []

    private let engine = Engine()
    private var loop: Task<Void, Never>?

    func start() {
        guard loop == nil else { return }
        enforcesGuardrails = true
        if GuardrailStatus.current().owner == nil { leftovers = Set((GuardrailStatus.saved()?.sessions ?? [:]).keys) }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.releaseGuardrails() }
        }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(for: Monitor.interval)
            }
        }
    }

    func tick() async {
        let snap = await engine.snapshot()
        let live = Set(snap.sessions.map(\.id))

        if enforcesGuardrails { applyGuardrails(snap) }

        // Throttling isn't inherited by children that already exist, and agents spawn new ones
        // constantly, so re-apply it to every member on every poll.
        for session in snap.sessions where isThrottled(session) {
            Control.setThrottled(session.workers, true)
        }
        throttled.formIntersection(live)
        paused = paused.filter { live.contains($0.key) && $0.value.contains(where: Control.isAlive) }

        for session in snap.sessions {
            var values = history[session.id] ?? []
            values.append(session.cpu)
            history[session.id] = Array(values.suffix(Self.historyLength))
        }
        history = history.filter { live.contains($0.key) }
        orphans = orphanTracker.update(snap, now: Date().timeIntervalSince1970)
        snapshot = snap
    }

    // MARK: guardrails

    /// Engaged sessions get throttled by the loop in `tick`, like ones the user throttled.
    private func applyGuardrails(_ snap: Snapshot) {
        // systemUptime stops during sleep, so a nap doesn't count as sustained load.
        let change = guardrail.update(snap, settings: guardrailSettings, throttled: throttled,
                                      now: ProcessInfo.processInfo.systemUptime)
        let release = leftovers.union(change.released)
        leftovers = []
        for s in snap.sessions where release.contains(s.id) && !isThrottled(s) {
            Control.setThrottled(s.procs, false)
        }
        if guardrailSettings.notify {
            for s in snap.sessions where change.engaged.contains(s.id) {
                if let reason = guardrail.engaged[s.id] { Notifier.autoThrottled(s, reason) }
            }
        }
        saveGuardrailStatus(enabled: guardrailSettings.enabled)
    }

    /// Nobody would lift the throttle after the app quits, so lift it on the way out.
    private func releaseGuardrails() {
        for s in snapshot.sessions where guardrail.engaged[s.id] != nil {
            Control.setThrottled(s.procs, false)
            guardrail.dismiss(s.id)
        }
        saveGuardrailStatus(enabled: false)
    }

    private func saveGuardrailStatus(enabled: Bool) {
        let status = GuardrailStatus(enabled: enabled, sessions: guardrail.engaged, owner: Control.current)
        guard status != savedStatus else { return }
        do {
            try status.save()
            savedStatus = status
        } catch {
            NSLog("agent-monitor: could not save guardrail status: \(error)")
        }
    }

    // MARK: controls

    func isAutoThrottled(_ s: Session) -> Bool { guardrail.engaged[s.id] != nil }
    func isThrottled(_ s: Session) -> Bool { throttled.contains(s.id) || isAutoThrottled(s) }
    func isPaused(_ s: Session) -> Bool { paused[s.id] != nil }

    func toggleThrottle(_ s: Session) {
        if isThrottled(s) {
            throttled.remove(s.id)
            guardrail.dismiss(s.id)
            Control.setThrottled(s.procs, false)
        } else {
            throttled.insert(s.id)
            Control.setThrottled(s.workers, true)
        }
    }

    func togglePause(_ s: Session) {
        if let stopped = paused.removeValue(forKey: s.id) {
            Control.resume(stopped)
            return
        }
        Task {
            let stopped = await engine.pause(s.id)
            if !stopped.isEmpty { paused[s.id] = stopped }
        }
    }

    func kill(_ s: Session) {
        paused[s.id] = nil
        Task { await Control.terminate(s.procs) }
    }

    func kill(_ p: Proc) {
        Task { await Control.terminate([p]) }
    }

    func cleanUpOrphans() {
        let procs = orphans.map(\.proc)
        Task { await Control.terminate(procs) }
    }
}
