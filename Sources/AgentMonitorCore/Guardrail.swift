import Foundation

/// User-chosen limits for auto-throttling. Off by default. A nil limit is not checked.
public struct GuardrailSettings: Codable, Equatable, Sendable {
    public var enabled = false
    /// Percent of one core, summed over the session.
    public var cpu: Double? = 300
    /// Bytes of physical footprint, summed over the session.
    public var memory: UInt64?
    /// How long a session must stay over a limit to be throttled, and under every limit to be released.
    public var seconds: Double = 60
    public var notify = false

    public init(enabled: Bool = false, cpu: Double? = 300, memory: UInt64? = nil,
                seconds: Double = 60, notify: Bool = false) {
        self.enabled = enabled
        self.cpu = cpu
        self.memory = memory
        self.seconds = seconds
        self.notify = notify
    }
}

/// Decides which sessions to auto-throttle. Only decides: the caller applies `Control.setThrottled`,
/// and nothing here ever pauses or kills.
///
/// A session trips once a single limit has been exceeded without a break for longer than
/// `seconds`. It stays tripped until it has been under every limit for just as long, because
/// throttling lowers CPU by itself and releasing on the first quiet sample would flap.
public struct Guardrail: Sendable {
    public enum Reason: String, Codable, CaseIterable, Sendable { case cpu, memory }

    public struct Change: Equatable, Sendable {
        /// Sessions to start throttling.
        public var engaged: [String] = []
        /// Sessions that were auto-throttled and should go back to normal priority.
        public var released: [String] = []
    }

    private struct State {
        var overSince: [Reason: Double] = [:]
        var tripped = false
        var underSince: Double?
    }

    private var states: [String: State] = [:]
    /// Sessions currently auto-throttled, by id, and which limit they broke.
    public private(set) var engaged: [String: Reason] = [:]

    public init() {}

    /// Call once per sample. `now` is in seconds, on a clock that stops during system sleep.
    /// Sessions in `throttled` were throttled by the user, so they are never taken over or released.
    public mutating func update(_ snap: Snapshot, settings: GuardrailSettings, throttled: Set<String> = [],
                                now: Double) -> Change {
        let sessions = snap.sessions
        let live = Set(sessions.map(\.id))
        states = states.filter { live.contains($0.key) }
        engaged = engaged.filter { live.contains($0.key) }

        var change = Change()
        guard settings.enabled else {
            change.released = engaged.keys.sorted()
            states = [:]
            engaged = [:]
            return change
        }

        for s in sessions {
            var state = states[s.id] ?? State()
            let over = Self.exceeded(s, settings)
            for reason in Reason.allCases {
                state.overSince[reason] = over.contains(reason) ? state.overSince[reason] ?? now : nil
            }

            if state.tripped {
                if over.isEmpty {
                    let since = state.underSince ?? now
                    state.underSince = since
                    if now - since > settings.seconds {
                        state = State()
                        if engaged.removeValue(forKey: s.id) != nil { change.released.append(s.id) }
                    }
                } else {
                    state.underSince = nil
                }
            } else if let reason = Reason.allCases.first(where: {
                state.overSince[$0].map { now - $0 > settings.seconds } ?? false
            }) {
                state.tripped = true
                if !throttled.contains(s.id) {
                    engaged[s.id] = reason
                    change.engaged.append(s.id)
                }
            }
            states[s.id] = state
        }
        return change
    }

    /// The user stopped the throttle by hand. The session stays tripped, so it is left alone until
    /// it recovers and then breaks a limit again.
    public mutating func dismiss(_ id: String) {
        engaged[id] = nil
    }

    private static func exceeded(_ s: Session, _ settings: GuardrailSettings) -> Set<Reason> {
        var over = Set<Reason>()
        if let limit = settings.cpu, s.cpu > limit { over.insert(.cpu) }
        if let limit = settings.memory, s.memory > limit { over.insert(.memory) }
        return over
    }
}

/// What the menu-bar app's guardrails are doing, saved to a file so that `--json` and `--text`,
/// which run as separate short-lived processes, can report it.
public struct GuardrailStatus: Codable, Equatable, Sendable {
    public var enabled: Bool
    /// Auto-throttled session ids and the limit each one broke.
    public var sessions: [String: Guardrail.Reason]
    /// The app that wrote this. Once it has exited, the status is stale.
    public var owner: ProcID?

    public static let off = GuardrailStatus(enabled: false, sessions: [:])

    public static let file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("AgentMonitor/guardrails.json")

    public init(enabled: Bool, sessions: [String: Guardrail.Reason], owner: ProcID? = nil) {
        self.enabled = enabled
        self.sessions = sessions
        self.owner = owner
    }

    /// The saved status, even if the app that wrote it has exited.
    public static func saved(at url: URL = file) -> GuardrailStatus? {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(GuardrailStatus.self, from: $0) }
    }

    /// The status of the running app, or `.off` when it isn't running.
    public static func current(at url: URL = file, isAlive: (ProcID) -> Bool = Control.isAlive) -> GuardrailStatus {
        guard let status = saved(at: url), let owner = status.owner, isAlive(owner) else { return .off }
        return status
    }

    public func save(to url: URL = file) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }
}
