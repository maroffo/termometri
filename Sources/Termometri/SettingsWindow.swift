// ABOUTME: Settings window with a sidebar: PWSweather, Windy, DIRIGERA, presence and the heater rule, one section each
// ABOUTME: One window for the app, opened from the panel's gear button or a thermometer window at the section it needs
import AppKit
import SwiftUI
import ThermometerCore

enum SettingsSection: String, CaseIterable, Identifiable {
    case pwsweather, windy, dirigera, presence, heater

    var id: Self { self }

    var title: String {
        switch self {
        case .pwsweather: return "PWSweather"
        case .windy: return "Windy.com"
        case .dirigera: return "DIRIGERA"
        case .presence: return "Presenza"
        case .heater: return "Termoventilatore"
        }
    }

    var symbol: String {
        switch self {
        case .pwsweather: return "icloud.and.arrow.up"
        case .windy: return "wind"
        case .dirigera: return "house"
        case .presence: return "iphone.radiowaves.left.and.right"
        case .heater: return "heater.vertical"
        }
    }
}

@MainActor
final class SettingsWindow: NSObject, ObservableObject, NSWindowDelegate {
    /// The section shown; it stays while the app runs, so the gear button reopens where the user left.
    @Published var section: SettingsSection? = .pwsweather
    private var window: NSWindow?

    func show(_ section: SettingsSection? = nil, monitor: ThermometerMonitor) {
        if let section { self.section = section }
        if window == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 780, height: 640),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered, defer: false
            )
            window.title = "Termometri · Impostazioni"
            window.minSize = NSSize(width: 640, height: 480)
            window.isReleasedWhenClosed = false
            window.contentViewController = NSHostingController(rootView: SettingsView(settings: self, monitor: monitor))
            window.delegate = self
            window.center()
            self.window = window
        }
        window?.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === window else { return }
        window = nil
    }
}

private struct SettingsView: View {
    @ObservedObject var settings: SettingsWindow
    @ObservedObject var monitor: ThermometerMonitor

    var body: some View {
        NavigationSplitView {
            List(SettingsSection.allCases, selection: $settings.section) { section in
                Label(section.title, systemImage: section.symbol)
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 240)
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let section = settings.section {
                        Text(section.title).font(.title2.bold())
                        content(section).id(section)
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder private func content(_ section: SettingsSection) -> some View {
        switch section {
        case .pwsweather:
            PWSSharingView(sharing: monitor.sharing, sensors: monitor.sensors)
        case .windy:
            PWSSharingView(sharing: monitor.windySharing, sensors: monitor.sensors)
        case .dirigera:
            DirigeraView(connection: monitor.dirigera, heater: monitor.heater)
        case .presence:
            HeaterPresenceView(presence: monitor.presence)
        case .heater:
            HeaterRuleView(heater: monitor.heater, connection: monitor.dirigera, sensors: monitor.sensors)
        }
    }
}
