// ABOUTME: Settings window with a sidebar: PWSweather, Windy, Apple Weather, DIRIGERA, presence and the heater rule
// ABOUTME: One window for the app, opened from the panel's gear button or a thermometer window at the section it needs
import AppKit
import SwiftUI
import ThermometerCore

/// The section shown; it stays while the app runs, so the gear button reopens where the user left.
@MainActor
private final class SettingsNavigation: ObservableObject {
    @Published var section: SettingsSection? = .pwsweather
}

/// Owns the window; the sidebar's state lives in SettingsNavigation, so a click there redraws only the window.
@MainActor
final class SettingsWindow: NSObject, ObservableObject, NSWindowDelegate {
    private let navigation = SettingsNavigation()
    private var window: NSWindow?

    func show(_ section: SettingsSection? = nil, monitor: ThermometerMonitor) {
        if let section { navigation.section = section }
        if window == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 780, height: 640),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered, defer: false
            )
            window.title = "Termometri · Impostazioni"
            window.minSize = NSSize(width: 640, height: 480)
            window.isReleasedWhenClosed = false
            window.contentViewController = NSHostingController(rootView: SettingsView(navigation: navigation, monitor: monitor))
            window.delegate = self
            window.center()
            self.window = window
        }
        window?.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    /// Dropping the content first takes the views down, so their onDisappear runs: the Presenza section stops listing.
    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === window else { return }
        window?.contentViewController = nil
        window = nil
    }
}

private struct SettingsView: View {
    @ObservedObject var navigation: SettingsNavigation
    @ObservedObject var monitor: ThermometerMonitor

    var body: some View {
        NavigationSplitView {
            List(SettingsSection.allCases, selection: $navigation.section) { section in
                Label(section.title, systemImage: section.symbol)
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 240)
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let section = navigation.section {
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
        case .weather:
            WeatherKitView(weather: monitor.weather)
        case .dirigera:
            DirigeraView(connection: monitor.dirigera, heater: monitor.heater)
        case .presence:
            HeaterPresenceView(presence: monitor.presence)
        case .heater:
            HeaterRuleView(heater: monitor.heater, connection: monitor.dirigera, sensors: monitor.sensors)
        }
    }
}
