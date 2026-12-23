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
        .defaultSize(width: 660, height: 700)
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
            if manager.mainStatus == .online || manager.routerStatus == .online || manager.embedderStatus == .online {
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
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Local AI Stack")
                    .font(.headline)
                Spacer()
                if !manager.memorySummary.isEmpty {
                    Text(manager.memorySummary)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
                Button(action: { manager.refreshStatus() }) {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.glass)
                .controlSize(.small)
                .accessibilityLabel("Refresh server status")
            }

            if manager.allowLAN, let ip = manager.localIPAddress() {
                Text("LAN Enabled · \(ip)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.orange)
            }

            Divider()

            let displayHost = (manager.allowLAN ? manager.localIPAddress() : nil) ?? "127.0.0.1"
            statusRow(title: "Main Model (:\(manager.mainPort))",
                      endpoint: "http://\(displayHost):\(manager.mainPort.trimmingCharacters(in: .whitespaces))/v1/chat/completions",
                      status: manager.mainStatus,
                      onStart: { manager.startMain() }, onStop: { manager.stopMain() })
            if manager.routerEnabled {
                statusRow(title: "Router (:\(manager.routerPort))",
                          endpoint: "http://\(displayHost):\(manager.routerPort.trimmingCharacters(in: .whitespaces))/v1/chat/completions",
                          status: manager.routerStatus,
                          onStart: { manager.startRouter() }, onStop: { manager.stopRouter() })
            }
            if manager.embedEnabled {
                statusRow(title: "Embedder (:\(manager.embedPort))",
                          endpoint: "http://\(displayHost):\(manager.embedPort.trimmingCharacters(in: .whitespaces))/v1/embeddings",
                          status: manager.embedderStatus,
                          onStart: { manager.startEmbedder() }, onStop: { manager.stopEmbedder() })
            }

            GlassEffectContainer(spacing: 4) {
                HStack(spacing: 6) {
                    Button("Full") { manager.applyPreset("full") }
                    Button("Light") { manager.applyPreset("light") }
                    Button("Max 32K") { manager.applyPreset("max") }
                    if manager.hasCustomProfile {
                        Button("Custom") { manager.loadCustomProfile() }
                    }
                }
            }
            .buttonStyle(.glass)
            .controlSize(.mini)

            if !manager.statusMessage.isEmpty {
                Text(manager.statusMessage)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            GlassEffectContainer(spacing: 4) {
                HStack(spacing: 8) {
                    Button("Start All") { manager.startStack() }
                        .buttonStyle(.glassProminent)
                        .disabled(manager.mainStatus == .online && (!manager.routerEnabled || manager.routerStatus == .online) && (!manager.embedEnabled || manager.embedderStatus == .online))

                    Button("Stop All") { manager.stopStack() }
                        .buttonStyle(.glass)
                        .disabled(manager.mainStatus == .offline && manager.routerStatus == .offline && manager.embedderStatus == .offline)

                    Spacer()

                    Button("Settings & Logs") {
                        NSApp.activate(ignoringOtherApps: true)
                        openWindow(id: "settings")
                    }
                    .buttonStyle(.glass)
                }
            }

            Divider()

            HStack {
                Toggle("Stop on quit", isOn: $manager.stopOnQuit)
                    .font(.caption)
                Spacer()
                Button("Quit") { NSApplication.shared.terminate(nil) }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 350)
    }

    private func statusRow(title: String, endpoint: String, status: ServerStatus, onStart: @escaping () -> Void, onStop: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Circle()
                    .fill(status == .online ? Color.green : (status == .loading ? Color.orange : Color.gray.opacity(0.5)))
                    .frame(width: 8, height: 8)
                Text(title)
                    .font(.subheadline)
                Spacer()
                Text(status.rawValue)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button(action: status == .offline ? onStart : onStop) {
                    Image(systemName: status == .offline ? "play.fill" : "stop.fill")
                        .font(.caption2)
                }
                .buttonStyle(.glass)
                .controlSize(.mini)
                .accessibilityLabel(status == .offline ? "Start \(title)" : "Stop \(title)")
            }
            HStack(spacing: 4) {
                Text(endpoint)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(endpoint, forType: .string)
                    manager.statusMessage = "Copied \(endpoint)"
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Copy endpoint URL")
                .accessibilityLabel("Copy \(title) endpoint URL")
            }
            .padding(.leading, 16)
        }
    }
}
