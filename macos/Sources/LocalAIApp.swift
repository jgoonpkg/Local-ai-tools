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
        .defaultSize(width: 820, height: 620)
        .commands {
            CommandGroup(replacing: .appSettings) { SettingsCommand() }
        }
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

private struct SettingsCommand: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Settings…") {
            NSApp.activate()
            openWindow(id: "settings")
        }
        .keyboardShortcut(",", modifiers: .command)
    }
}

/// Preset switcher shared by the menu bar and the General settings pane.
struct PresetPicker: View {
    @ObservedObject var manager: ServerManager
    // shortcut: highlights the last preset applied, not the live config; derive it if ServerManager ever exposes one.
    @AppStorage("lai_ui_preset") private var selected = ""
    @Namespace private var namespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 2) {
            segment("Full", id: "full") { manager.applyPreset("full") }
            segment("Light", id: "light") { manager.applyPreset("light") }
            segment("Max 32K", id: "max") { manager.applyPreset("max") }
            if manager.hasCustomProfile {
                segment("Custom", id: "custom") { manager.loadCustomProfile() }
            }
        }
        .padding(2)
        .background(.quaternary.opacity(0.5), in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Preset")
    }

    private func segment(_ title: String, id: String, apply: @escaping () -> Void) -> some View {
        Button {
            apply()
            withAnimation(reduceMotion ? nil : .snappy) { selected = id }
        } label: {
            Text(title)
                .font(.caption.weight(selected == id ? .semibold : .regular))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
                .contentShape(Capsule())
                .background {
                    if selected == id {
                        Capsule()
                            .fill(.tint.opacity(0.25))
                            .matchedGeometryEffect(id: "selection", in: namespace)
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected == id ? .isSelected : [])
    }
}

extension ServerStatus {
    var color: Color {
        switch self {
        case .online: .green
        case .loading: .orange
        case .offline: .gray
        }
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
                Text(manager.memorySummary)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
                    .animation(.default, value: manager.memorySummary)
                Button { manager.refreshStatus() } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.glass)
                .controlSize(.small)
                .help("Refresh server status")
                .accessibilityLabel("Refresh server status")
            }

            if manager.allowLAN, let ip = manager.localIPAddress() {
                Text("LAN Enabled · \(ip)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.orange)
            }

            Divider()

            serviceRow("Main Model", port: manager.mainPort, path: "/v1/chat/completions",
                       status: manager.mainStatus,
                       onStart: { manager.startMain() }, onStop: { manager.stopMain() })
            if manager.routerEnabled {
                serviceRow("Router", port: manager.routerPort, path: "/v1/chat/completions",
                           status: manager.routerStatus,
                           onStart: { manager.startRouter() }, onStop: { manager.stopRouter() })
            }
            if manager.embedEnabled {
                serviceRow("Embedder", port: manager.embedPort, path: "/v1/embeddings",
                           status: manager.embedderStatus,
                           onStart: { manager.startEmbedder() }, onStop: { manager.stopEmbedder() })
            }

            PresetPicker(manager: manager)

            if !manager.statusMessage.isEmpty {
                Text(manager.statusMessage)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .contentTransition(.numericText())
                    .animation(.default, value: manager.statusMessage)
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
                        NSApp.activate()
                        openWindow(id: "settings")
                    }
                    .buttonStyle(.glass)
                    .keyboardShortcut(",", modifiers: .command)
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
        .frame(width: 320)
    }

    private func serviceRow(_ name: String, port: String, path: String, status: ServerStatus,
                            onStart: @escaping () -> Void, onStop: @escaping () -> Void) -> some View {
        let port = port.trimmingCharacters(in: .whitespaces)
        let host = (manager.allowLAN ? manager.localIPAddress() : nil) ?? "127.0.0.1"
        let endpoint = "http://\(host):\(port)\(path)"
        return HStack(spacing: 8) {
            Circle()
                .fill(status.color)
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                    .font(.subheadline)
                Text(":\(port) · \(status.rawValue)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
                    .animation(.default, value: status)
            }
            .help(endpoint)
            Spacer()
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(endpoint, forType: .string)
                manager.statusMessage = "Copied \(name) endpoint"
            } label: {
                Image(systemName: "doc.on.doc")
            }
            .buttonStyle(.borderless)
            .help("Copy \(endpoint)")
            .accessibilityLabel("Copy \(name) endpoint URL")
            Button(action: status == .offline ? onStart : onStop) {
                Image(systemName: status == .offline ? "play.fill" : "stop.fill")
                    .frame(width: 12)
            }
            .buttonStyle(.glass)
            .controlSize(.small)
            .help(status == .offline ? "Start \(name)" : "Stop \(name)")
            .accessibilityLabel(status == .offline ? "Start \(name)" : "Stop \(name)")
        }
    }
}
