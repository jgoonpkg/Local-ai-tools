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
            Image(nsImage: menuBarStatusImage)
        }
        .menuBarExtraStyle(.window)

        Window("Local AI Stack Settings", id: "settings") {
            SettingsView(manager: manager)
        }
        .defaultSize(width: 620, height: 640)
    }

    private var menuBarStatusImage: NSImage {
        let size = NSSize(width: 22, height: 18)
        let img = NSImage(size: size, flipped: false) { _ in
            if let sym = NSImage(systemSymbolName: "cpu", accessibilityDescription: "Local AI") {
                let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
                let tinted = sym.withSymbolConfiguration(cfg)
                NSColor.labelColor.set()
                tinted?.draw(in: NSRect(x: 1, y: 2, width: 15, height: 15))
            }
            let dotColor: NSColor
            if manager.mainStatus == .online {
                dotColor = .systemGreen
            } else if manager.mainStatus == .loading || manager.routerStatus == .loading || manager.embedderStatus == .loading {
                dotColor = .systemOrange
            } else {
                dotColor = .systemGray
            }
            dotColor.setFill()
            NSBezierPath(ovalIn: NSRect(x: 15, y: 11, width: 6, height: 6)).fill()
            return true
        }
        img.isTemplate = false
        return img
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

            statusRow(title: "Main Model (:\(manager.mainPort))", status: manager.mainStatus)
            if manager.routerEnabled {
                statusRow(title: "Decision Router (:\(manager.routerPort))", status: manager.routerStatus)
            }
            if manager.embedEnabled {
                statusRow(title: "Embedder (:\(manager.embedPort))", status: manager.embedderStatus)
            }

            if !manager.statusMessage.isEmpty {
                Text(manager.statusMessage)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                Button("Start") { manager.startStack() }
                    .buttonStyle(.borderedProminent)
                    .disabled(manager.mainStatus == .online && (!manager.routerEnabled || manager.routerStatus == .online) && (!manager.embedEnabled || manager.embedderStatus == .online))

                Button("Stop") { manager.stopStack() }
                    .buttonStyle(.bordered)
                    .disabled(manager.mainStatus == .offline && manager.routerStatus == .offline && manager.embedderStatus == .offline)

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
