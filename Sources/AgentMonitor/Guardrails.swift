import AgentMonitorCore
import SwiftUI
import UserNotifications

extension GuardrailSettings {
    private static let key = "guardrails"

    static func load() -> GuardrailSettings {
        UserDefaults.standard.data(forKey: key)
            .flatMap { try? JSONDecoder().decode(GuardrailSettings.self, from: $0) } ?? GuardrailSettings()
    }

    func store() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.key) }
    }
}

struct GuardrailControls: View {
    @Bindable var monitor: Monitor
    @State private var notificationsDenied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Auto-throttle heavy sessions", isOn: $monitor.guardrailSettings.enabled)
                .toggleStyle(.checkbox)
                .help("Moves a session's builds and tests to background priority. Never kills anything.")
            if monitor.guardrailSettings.enabled {
                HStack(spacing: 10) {
                    Picker("CPU", selection: $monitor.guardrailSettings.cpu) {
                        Text("Off").tag(Double?.none)
                        ForEach([100.0, 200, 300, 400, 600, 800], id: \.self) {
                            Text("> \(formatCPU($0))").tag(Double?.some($0))
                        }
                    }
                    Picker("Memory", selection: $monitor.guardrailSettings.memory) {
                        Text("Off").tag(UInt64?.none)
                        ForEach([2, 4, 8, 16, 32, 64] as [UInt64], id: \.self) {
                            Text("> \($0) GB").tag(UInt64?.some($0 << 30))
                        }
                    }
                    Picker("for", selection: $monitor.guardrailSettings.seconds) {
                        ForEach([10.0, 30, 60, 120, 300], id: \.self) {
                            Text($0 < 60 ? "\(Int($0)) s" : "\(Int($0) / 60) min").tag($0)
                        }
                    }
                }
                .controlSize(.small)
                .fixedSize()
                if Notifier.isAvailable {
                    Toggle("Notify me", isOn: Binding(get: { monitor.guardrailSettings.notify }, set: setNotify))
                        .toggleStyle(.checkbox)
                    if notificationsDenied {
                        Text("Allow notifications for Agent Monitor in System Settings first.")
                            .font(.caption).foregroundStyle(.red)
                    }
                }
            }
        }
    }

    private func setNotify(_ on: Bool) {
        notificationsDenied = false
        guard on else {
            monitor.guardrailSettings.notify = false
            return
        }
        Task {
            let allowed = await Notifier.requestPermission()
            monitor.guardrailSettings.notify = allowed
            notificationsDenied = !allowed
        }
    }
}

enum Notifier {
    /// UNUserNotificationCenter crashes outside an .app bundle, e.g. under `swift run`.
    static var isAvailable: Bool { Bundle.main.bundleIdentifier != nil }

    static func requestPermission() async -> Bool {
        guard isAvailable else { return false }
        return (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])) ?? false
    }

    static func autoThrottled(_ s: Session, _ reason: Guardrail.Reason) {
        guard isAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = "Throttled \(s.title)"
        let usage = reason == .cpu ? "\(formatCPU(s.cpu)) CPU" : "\(formatMemory(s.memory)) of memory"
        content.body = "\(s.agent.name) is using \(usage). Its builds and tests now run at background priority."
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "guardrail-\(s.id)", content: content, trigger: nil))
    }
}
