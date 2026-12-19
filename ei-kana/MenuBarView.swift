import SwiftUI
import ServiceManagement

struct MenuBarView: View {
    @ObservedObject var monitor: KeyboardMonitor
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var inputSources: [InputSourceInfo] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(monitor.monitoringStatus)
                .font(.caption)
                .foregroundColor(monitor.hasInputMonitoringAccess ? .secondary : .orange)
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                Text(diagnostics)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            if !monitor.hasInputMonitoringAccess {
                Button("Allow Input Monitoring…") {
                    monitor.requestInputMonitoringPermission()
                }
            }
            if monitor.needsPostEventAccess && !monitor.hasPostEventAccess {
                Text("Accessibility permission needed for reliable switching")
                    .font(.caption)
                    .foregroundColor(.orange)
                Button("Allow Accessibility…") {
                    monitor.requestPostEventPermission()
                }
            }

            HStack {
                Text("Enabled")
                Spacer()
                Toggle("", isOn: $monitor.isEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            HStack {
                Text("Launch at Login")
                Spacer()
                Toggle("", isOn: $launchAtLogin)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .onChange(of: launchAtLogin) { _, newValue in
                        setLaunchAtLogin(newValue)
                    }
            }

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                Text("Left ⌘")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Picker("", selection: $monitor.englishInputSourceID) {
                    ForEach(inputSources) { source in
                        Text(source.name).tag(source.id)
                    }
                }
                .labelsHidden()
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Right ⌘")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Picker("", selection: $monitor.japaneseInputSourceID) {
                    ForEach(inputSources) { source in
                        Text(source.name).tag(source.id)
                    }
                }
                .labelsHidden()
            }

            Divider()

            Button("Quit") {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q")
        }
        .padding(12)
        .fixedSize()
        .onAppear {
            inputSources = monitor.getSelectableInputSources()
        }
    }

    private var diagnostics: String {
        let time = monitor.lastHIDEvent?.formatted(date: .omitted, time: .standard) ?? "—"
        var status = "Held \(monitor.heldCount) · Last HID \(time)"
        if let drop = monitor.lastDrop {
            status += " · Last drop \(drop.reason.rawValue)"
        }
        return status
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            print("Failed to \(enabled ? "enable" : "disable") launch at login: \(error)")
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }
}
