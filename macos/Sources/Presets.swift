import SwiftUI

/// A user-labelled model served on its own port, beside main, router and embedder.
public struct ExtraModel: Codable, Identifiable, Equatable {
    public var id = UUID()
    public var label: String
    public var model: String
    public var port: String

    // Named by port, never by label, so a label can't reach the file system.
    var processName: String { "extra-\(port)" }
}

public struct Preset: Codable, Identifiable {
    public var name: String
    public var profile: StackProfile
    public var id: String { name }
}

extension ServerManager {
    static func loadStored<T: Decodable>(_ key: String) -> T? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    static func store<T: Encodable>(_ value: T, _ key: String) {
        if let data = try? JSONEncoder().encode(value) { UserDefaults.standard.set(data, forKey: key) }
    }

    /// The single "Custom" profile of earlier versions becomes the first named preset.
    static func initialPresets() -> [Preset] {
        if let saved: [Preset] = loadStored("lai_presets") { return saved }
        guard let old: StackProfile = loadStored("lai_custom_profile") else { return [] }
        return [Preset(name: "Custom", profile: old)]
    }

    var currentProfile: StackProfile {
        StackProfile(
            mainModel: mainModel, mainPort: mainPort, mainKVSize: mainKVSize, kvBits: kvBits,
            thinkingBudget: thinkingBudget, apcEnabled: apcEnabled, mainExtraFlags: mainExtraFlags,
            routerEnabled: routerEnabled, routerModel: routerModel, routerPort: routerPort,
            routerKVSize: routerKVSize, routerExtraFlags: routerExtraFlags,
            embedEnabled: embedEnabled, embedModel: embedModel, embedPort: embedPort,
            embedExtraFlags: embedExtraFlags, allowLAN: allowLAN, extras: extras, maxTokens: maxTokens,
            fullContext: fullContext, readChunkSize: readChunkSize
        )
    }

    /// Saving under an existing name replaces that preset.
    func savePreset(named raw: String) {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let preset = Preset(name: name, profile: currentProfile)
        if let index = presets.firstIndex(where: { $0.name == name }) {
            presets[index] = preset
        } else {
            presets.append(preset)
        }
        statusMessage = "Saved preset “\(name)”"
    }

    func deletePreset(_ name: String) {
        presets.removeAll { $0.name == name }
        statusMessage = "Deleted preset “\(name)”"
    }

    func applySaved(_ preset: Preset) {
        let wasRunning =
            mainStatus != .offline || routerStatus != .offline || embedderStatus != .offline
            || extraStatus.values.contains { $0 != .offline }
        // Stop first, while ports and names still describe the running servers, and wait for them to exit.
        if wasRunning { stopStack(wait: true) }
        startProblem = nil
        let p = preset.profile
        mainModel = p.mainModel
        mainPort = p.mainPort
        mainKVSize = p.mainKVSize
        kvBits = p.kvBits
        thinkingBudget = p.thinkingBudget
        apcEnabled = p.apcEnabled
        mainExtraFlags = p.mainExtraFlags
        routerEnabled = p.routerEnabled
        routerModel = p.routerModel
        routerPort = p.routerPort
        routerKVSize = p.routerKVSize
        routerExtraFlags = p.routerExtraFlags
        embedEnabled = p.embedEnabled
        embedModel = p.embedModel
        embedPort = p.embedPort
        embedExtraFlags = p.embedExtraFlags
        allowLAN = p.allowLAN
        extras = p.extras ?? []
        maxTokens = p.maxTokens ?? "auto"
        fullContext = p.fullContext ?? false
        readChunkSize = p.readChunkSize ?? ""
        if wasRunning { startStack() }
        statusMessage = startProblem ?? "Preset: \(preset.name)"
    }

    func addExtra() {
        let used = [mainPort, routerPort, embedPort, jobsPort] + extras.map(\.port)
        let port = (8083...8999).map(String.init).first { !used.contains($0) } ?? ""
        extras.append(ExtraModel(label: "New model", model: "", port: port))
    }

    func removeExtra(_ extra: ExtraModel) {
        stopExtra(extra)
        extras.removeAll { $0.id == extra.id }
    }

    func startExtra(_ extra: ExtraModel) {
        guard let py = python() else { return }
        let taken = [mainPort, routerPort, embedPort, jobsPort] + extras.filter { $0.id != extra.id }.map(\.port)
        guard UInt16(extra.port) != nil, !taken.contains(extra.port) else {
            reportProblem("\(extra.label): pick a port no other model uses")
            return
        }
        let model = expand(extra.model)
        guard !model.isEmpty, extraStatus[extra.id, default: .offline] == .offline else { return }
        try? FileManager.default.createDirectory(atPath: expand(logsDir), withIntermediateDirectories: true)
        var args = ["-m", serverModule, "--host", bindHost, "--port", extra.port, "--model", model]
        if serverModule == "mlx_vlm.server" { args += ["--max-num-seqs", "1"] }
        if spawnServer(name: extra.processName, python: py, args: args, env: ProcessInfo.processInfo.environment) {
            extraStatus[extra.id] = .loading
            startedExtras.insert(extra.id)
            statusMessage = "Starting \(extra.label) (:\(extra.port))..."
        }
    }

    func stopExtra(_ extra: ExtraModel, sync: Bool = false) {
        stopServer(name: extra.processName, sync: sync)
        startedExtras.remove(extra.id)
        extraStatus[extra.id] = .offline
    }
}

/// Saved presets, shown under the built-in segments in the menu bar and in settings.
struct SavedPresetsMenu: View {
    @ObservedObject var manager: ServerManager

    var body: some View {
        Menu("Saved presets") {
            ForEach(manager.presets) { preset in
                Button(preset.name) { manager.applySaved(preset) }
            }
        }
        .disabled(manager.presets.isEmpty)
    }
}

struct PresetEditor: View {
    @ObservedObject var manager: ServerManager
    @State private var name = ""

    var body: some View {
        LabeledContent("Save current as") {
            TextField("Preset name", text: $name, prompt: Text("e.g. 4B reading"))
                .labelsHidden()
            Button("Save") {
                manager.savePreset(named: name)
                name = ""
            }
            .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        ForEach(manager.presets) { preset in
            LabeledContent(preset.name) {
                Button("Apply") { manager.applySaved(preset) }
                Button("Update") { manager.savePreset(named: preset.name) }
                    .help("Replace this preset with the current settings")
                Button("Delete", role: .destructive) { manager.deletePreset(preset.name) }
            }
        }
    }
}

struct ExtraModelsPane: View {
    @ObservedObject var manager: ServerManager

    var body: some View {
        ForEach($manager.extras) { $extra in
            let running = manager.extraStatus[extra.id, default: .offline] != .offline
            Section(extra.label) {
                TextField("Label", text: $extra.label)
                LabeledContent("Path or HF repo ID") {
                    TextField("Model", text: $extra.model).labelsHidden()
                    Button("Browse…") {
                        manager.pickFolder(title: "Select Model Folder") { extra.model = $0 }
                    }
                }
                // The port names the running process, so it is fixed while the server is up.
                TextField("Port", text: $extra.port).disabled(running)
                LabeledContent(manager.extraStatus[extra.id, default: .offline].rawValue) {
                    Button(running ? "Stop" : "Start") {
                        if running { manager.stopExtra(extra) } else { manager.startExtra(extra) }
                    }
                    Button("Remove", role: .destructive) { manager.removeExtra(extra) }
                }
            }
        }
        Section {
            Button("Add Model", systemImage: "plus") { manager.addExtra() }
        }
    }
}
