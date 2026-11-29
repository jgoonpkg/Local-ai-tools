import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var manager: ServerManager?
    func applicationWillTerminate(_ notification: Notification) {
        if let mgr = manager, mgr.stopOnQuit {
            mgr.stopStack(onlyIfStartedByApp: true)
        }
    }
}

@main
struct LocalAIApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var manager = ServerManager()

    var body: some Scene {
        MenuBarExtra {
            MenuBarContentView(manager: manager)
                .onAppear { delegate.manager = manager }
        } label: {
            Label("Local AI", systemImage: menuBarIcon)
        }
        .menuBarExtraStyle(.window)

        Window("Local AI Stack Settings", id: "settings") {
            SettingsView(manager: manager)
        }
        .defaultSize(width: 620, height: 640)
    }

    private var menuBarIcon: String {
        if manager.mainStatus == .online { return "cpu.fill" }
        if manager.mainStatus == .loading || manager.routerStatus == .loading { return "ellipsis.circle" }
        return "cpu"
    }
}

struct MenuBarContentView: View {
    @ObservedObject var manager: ServerManager
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Local AI Stack")
                    .font(.headline)
                Spacer()
                Button(action: { manager.refreshStatus() }) {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.plain)
            }

            Divider()

            statusRow(title: "Main + Embedder (:\(manager.mainPort))", status: manager.mainStatus)
            if manager.routerEnabled {
                statusRow(title: "Decision Router (:\(manager.routerPort))", status: manager.routerStatus)
            }

            if !manager.statusMessage.isEmpty {
                Text(manager.statusMessage)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                Button("Start") { manager.startStack() }
                    .buttonStyle(.borderedProminent)
                    .disabled(manager.mainStatus == .online && (!manager.routerEnabled || manager.routerStatus == .online))

                Button("Stop") { manager.stopStack() }
                    .buttonStyle(.bordered)
                    .disabled(manager.mainStatus == .offline && manager.routerStatus == .offline)

                Spacer()

                Button("Settings & Logs") {
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: "settings")
                }
                .buttonStyle(.bordered)
            }

            Divider()

            HStack {
                Toggle("Stop servers on quit", isOn: $manager.stopOnQuit)
                    .font(.caption)
                Spacer()
                Button("Quit") { NSApplication.shared.terminate(nil) }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 310)
    }

    private func statusRow(title: String, status: ServerStatus) -> some View {
        HStack {
            Circle()
                .fill(status == .online ? Color.green : (status == .loading ? Color.orange : Color.gray.opacity(0.5)))
                .frame(width: 8, height: 8)
            Text(title)
                .font(.subheadline)
            Spacer()
            Text(status.rawValue)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
