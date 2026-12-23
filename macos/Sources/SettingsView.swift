import SwiftUI

struct SettingsView: View {
    @ObservedObject var manager: ServerManager

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                GroupBox("Profiles, Network & Lifecycle") {
                    VStack(alignment: .leading, spacing: 10) {
                        GlassEffectContainer(spacing: 4) {
                            HStack(spacing: 8) {
                                Text("Presets:")
                                    .frame(width: 110, alignment: .trailing)
                                Button("Full 3-Port") { manager.applyPreset("full") }
                                Button("Light Mode") { manager.applyPreset("light") }
                                Button("Main 32K") { manager.applyPreset("max") }
                                Spacer()
                                Button("Save Custom") { manager.saveCustomProfile() }
                                Button("Load Custom") { manager.loadCustomProfile() }
                                    .disabled(!manager.hasCustomProfile)
                            }
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)

                        HStack(spacing: 16) {
                            Toggle("Auto-start on launch", isOn: $manager.autoStartOnLaunch)
                            Toggle("Stop servers on quit", isOn: $manager.stopOnQuit)
                        }
                        .padding(.leading, 118)

                        HStack {
                            Toggle("Allow LAN connections (bind 0.0.0.0)", isOn: $manager.allowLAN)
                            if manager.allowLAN, let ip = manager.localIPAddress() {
                                Text("LAN IP: \(ip)")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.leading, 118)
                    }
                    .padding(8)
                }

                GroupBox("Runtime & Backend") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Python:")
                                .frame(width: 110, alignment: .trailing)
                            TextField("~/local-ai/.venv/bin/python", text: $manager.pythonPath)
                                .textFieldStyle(.roundedBorder)
                            Button("Browse...") { manager.pickFile(title: "Select Python Executable") { manager.pythonPath = $0 } }
                        }
                        HStack {
                            Text("Server Module:")
                                .frame(width: 110, alignment: .trailing)
                            Picker("", selection: $manager.serverModule) {
                                Text("mlx_vlm.server (LM + Embedder + APC)").tag("mlx_vlm.server")
                                Text("mlx_lm.server (Text LLM only)").tag("mlx_lm.server")
                            }
                            .labelsHidden()
                        }
                        HStack {
                            Text("Logs Folder:")
                                .frame(width: 110, alignment: .trailing)
                            TextField("~/local-ai/logs", text: $manager.logsDir)
                                .textFieldStyle(.roundedBorder)
                            Button("Browse...") { manager.pickFolder(title: "Select Logs Folder") { manager.logsDir = $0 } }
                        }
                    }
                    .padding(8)
                }

                GroupBox("Main Model (Local Path or HF Repo ID)") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Main Model:")
                                .frame(width: 110, alignment: .trailing)
                            TextField("~/local-ai/models/main-lm", text: $manager.mainModel)
                                .textFieldStyle(.roundedBorder)
                            Button("Browse...") { manager.pickFolder(title: "Select Main Model Folder") { manager.mainModel = $0 } }
                        }
                        HStack {
                            Text("Port:")
                                .frame(width: 110, alignment: .trailing)
                            TextField("8080", text: $manager.mainPort).textFieldStyle(.roundedBorder).frame(width: 80)
                            if manager.serverModule == "mlx_vlm.server" {
                                Text("KV Size:")
                                TextField("24576", text: $manager.mainKVSize).textFieldStyle(.roundedBorder).frame(width: 70)
                                Text("KV Bits:")
                                TextField("4", text: $manager.kvBits).textFieldStyle(.roundedBorder).frame(width: 45)
                                Text("Think:")
                                TextField("1024", text: $manager.thinkingBudget).textFieldStyle(.roundedBorder).frame(width: 60)
                            }
                        }
                        HStack {
                            Text("Extra Flags:")
                                .frame(width: 110, alignment: .trailing)
                            TextField("Optional (e.g. --draft-model ...)", text: $manager.mainExtraFlags).textFieldStyle(.roundedBorder)
                        }
                        if manager.serverModule == "mlx_vlm.server" {
                            Toggle("Enable APC (Prefix Cache, 64 blocks)", isOn: $manager.apcEnabled).padding(.leading, 118)
                        }
                    }
                    .padding(8)
                }

                GroupBox("Decision / Router Model") {
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle("Enable Decision / Router Server", isOn: $manager.routerEnabled)
                        if manager.routerEnabled {
                            HStack {
                                Text("Router Model:")
                                    .frame(width: 110, alignment: .trailing)
                                TextField("~/local-ai/models/router", text: $manager.routerModel).textFieldStyle(.roundedBorder)
                                Button("Browse...") { manager.pickFolder(title: "Select Router Model Folder") { manager.routerModel = $0 } }
                            }
                            HStack {
                                Text("Port:")
                                    .frame(width: 110, alignment: .trailing)
                                TextField("8081", text: $manager.routerPort).textFieldStyle(.roundedBorder).frame(width: 80)
                                if manager.serverModule == "mlx_vlm.server" {
                                    Text("KV Size:")
                                    TextField("8192", text: $manager.routerKVSize).textFieldStyle(.roundedBorder).frame(width: 70)
                                }
                            }
                            HStack {
                                Text("Extra Flags:")
                                    .frame(width: 110, alignment: .trailing)
                                TextField("Optional CLI flags", text: $manager.routerExtraFlags).textFieldStyle(.roundedBorder)
                            }
                        }
                    }
                    .padding(8)
                }

                GroupBox("Embedding Model") {
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle("Enable Embedder Server", isOn: $manager.embedEnabled)
                        if manager.embedEnabled {
                            HStack {
                                Text("Embedder Model:")
                                    .frame(width: 110, alignment: .trailing)
                                TextField("~/local-ai/models/embedder", text: $manager.embedModel).textFieldStyle(.roundedBorder)
                                Button("Browse...") { manager.pickFolder(title: "Select Embedder Model Folder") { manager.embedModel = $0 } }
                            }
                            HStack {
                                Text("Port:")
                                    .frame(width: 110, alignment: .trailing)
                                TextField("8082", text: $manager.embedPort).textFieldStyle(.roundedBorder).frame(width: 80)
                            }
                            HStack {
                                Text("Extra Flags:")
                                    .frame(width: 110, alignment: .trailing)
                                TextField("Optional CLI flags", text: $manager.embedExtraFlags).textFieldStyle(.roundedBorder)
                            }
                        }
                    }
                    .padding(8)
                }

                GroupBox("Live Logs") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Picker("Log", selection: $manager.selectedLogTab) {
                                Text("server.log").tag("server")
                                Text("router.log").tag("router")
                                Text("embedder.log").tag("embedder")
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 270)
                            .onChange(of: manager.selectedLogTab) { manager.refreshLogTail() }
                            Spacer()
                            GlassEffectContainer(spacing: 4) {
                                HStack(spacing: 8) {
                                    Button("Refresh") { manager.refreshLogTail() }
                                    Button("Clear") { manager.clearCurrentLog() }
                                    Button("Open in Finder") { manager.openLogsInFinder() }
                                }
                            }
                            .buttonStyle(.glass)
                        }
                        .controlSize(.small)
                        ScrollView {
                            Text(manager.logTailText)
                                .font(.system(.caption, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                        .frame(height: 160)
                        .padding(6)
                        .background(Color.black.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .padding(8)
                }
            }
            .padding(16)
        }
        .frame(minWidth: 620, minHeight: 620)
    }
}
