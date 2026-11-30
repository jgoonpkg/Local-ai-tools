import AppKit
import Foundation
import Combine

public enum ServerStatus: String {
    case offline = "Offline"
    case loading = "Loading..."
    case online = "Online"
}

public final class ServerManager: ObservableObject {
    @Published public var pythonPath: String = UserDefaults.standard.string(forKey: "lai_python") ?? "~/local-ai/.venv/bin/python" {
        didSet { UserDefaults.standard.set(pythonPath, forKey: "lai_python") }
    }
    @Published public var serverModule: String = UserDefaults.standard.string(forKey: "lai_module") ?? "mlx_vlm.server" {
        didSet { UserDefaults.standard.set(serverModule, forKey: "lai_module") }
    }
    @Published public var logsDir: String = UserDefaults.standard.string(forKey: "lai_logs_dir") ?? "~/local-ai/logs" {
        didSet { UserDefaults.standard.set(logsDir, forKey: "lai_logs_dir") }
    }

    // Main + Embedder
    @Published public var mainModel: String = UserDefaults.standard.string(forKey: "lai_main_model") ?? "~/local-ai/models/main-vlm" {
        didSet { UserDefaults.standard.set(mainModel, forKey: "lai_main_model") }
    }
    @Published public var embedEnabled: Bool = UserDefaults.standard.object(forKey: "lai_embed_on") as? Bool ?? true {
        didSet { UserDefaults.standard.set(embedEnabled, forKey: "lai_embed_on") }
    }
    @Published public var embedModel: String = UserDefaults.standard.string(forKey: "lai_embed_model") ?? "~/local-ai/models/embedder" {
        didSet { UserDefaults.standard.set(embedModel, forKey: "lai_embed_model") }
    }
    @Published public var embedPort: String = UserDefaults.standard.string(forKey: "lai_embed_port") ?? "8082" {
        didSet { UserDefaults.standard.set(embedPort, forKey: "lai_embed_port") }
    }
    @Published public var mainPort: String = UserDefaults.standard.string(forKey: "lai_main_port") ?? "8080" {
        didSet { UserDefaults.standard.set(mainPort, forKey: "lai_main_port") }
    }
    @Published public var mainKVSize: String = UserDefaults.standard.string(forKey: "lai_main_kv") ?? "24576" {
        didSet { UserDefaults.standard.set(mainKVSize, forKey: "lai_main_kv") }
    }
    @Published public var kvBits: String = UserDefaults.standard.string(forKey: "lai_kv_bits") ?? "4" {
        didSet { UserDefaults.standard.set(kvBits, forKey: "lai_kv_bits") }
    }
    @Published public var thinkingBudget: String = UserDefaults.standard.string(forKey: "lai_think") ?? "1024" {
        didSet { UserDefaults.standard.set(thinkingBudget, forKey: "lai_think") }
    }
    @Published public var apcEnabled: Bool = UserDefaults.standard.object(forKey: "lai_apc") as? Bool ?? true {
        didSet { UserDefaults.standard.set(apcEnabled, forKey: "lai_apc") }
    }

    // Decision / Router
    @Published public var routerEnabled: Bool = UserDefaults.standard.object(forKey: "lai_router_on") as? Bool ?? true {
        didSet { UserDefaults.standard.set(routerEnabled, forKey: "lai_router_on") }
    }
    @Published public var routerModel: String = UserDefaults.standard.string(forKey: "lai_router_model") ?? "~/local-ai/models/router" {
        didSet { UserDefaults.standard.set(routerModel, forKey: "lai_router_model") }
    }
    @Published public var routerPort: String = UserDefaults.standard.string(forKey: "lai_router_port") ?? "8081" {
        didSet { UserDefaults.standard.set(routerPort, forKey: "lai_router_port") }
    }
    @Published public var routerKVSize: String = UserDefaults.standard.string(forKey: "lai_router_kv") ?? "8192" {
        didSet { UserDefaults.standard.set(routerKVSize, forKey: "lai_router_kv") }
    }

    @Published public var stopOnQuit: Bool = UserDefaults.standard.bool(forKey: "lai_stop_quit") {
        didSet { UserDefaults.standard.set(stopOnQuit, forKey: "lai_stop_quit") }
    }

    // Live State
    @Published public var mainStatus: ServerStatus = .offline
    @Published public var routerStatus: ServerStatus = .offline
    @Published public var embedderStatus: ServerStatus = .offline
    @Published public var statusMessage: String = ""
    @Published public var selectedLogTab: String = "server"
    @Published public var logTailText: String = ""

    public var didStartMain: Bool = false
    public var didStartRouter: Bool = false
    public var didStartEmbedder: Bool = false
    private var pollTimer: Timer? = nil

    public init() {
        refreshStatus()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            self?.refreshStatus()
        }
    }

    public func expand(_ value: String) -> String {
        let t = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasPrefix("~") ? (t as NSString).expandingTildeInPath : t
    }

    private func pidFile(_ name: String) -> String {
        expand(logsDir) + "/\(name).pid"
    }

    private func logFile(_ name: String) -> String {
        expand(logsDir) + "/\(name).log"
    }

    private func isPidAlive(_ name: String) -> Bool {
        guard let str = try? String(contentsOfFile: pidFile(name), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              let pid = Int32(str), pid > 0 else { return false }
        return kill(pid, 0) == 0
    }

    private func checkHealth(port: String) async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port.trimmingCharacters(in: .whitespaces))/health") else { return false }
        var req = URLRequest(url: url, timeoutInterval: 1.2)
        req.httpMethod = "GET"
        guard let (_, resp) = try? await URLSession.shared.data(for: req) else { return false }
        return (resp as? HTTPURLResponse)?.statusCode == 200
    }

    public func refreshStatus() {
        let mPort = mainPort
        let rPort = routerPort
        let rOn = routerEnabled
        let ePort = embedPort
        let eOn = embedEnabled
        Task {
            let mUp = await checkHealth(port: mPort)
            let rUp = rOn ? await checkHealth(port: rPort) : false
            let eUp = eOn ? await checkHealth(port: ePort) : false
            await MainActor.run {
                self.mainStatus = mUp ? .online : (self.isPidAlive("server") ? .loading : .offline)
                self.routerStatus = !rOn ? .offline : (rUp ? .online : (self.isPidAlive("router") ? .loading : .offline))
                self.embedderStatus = !eOn ? .offline : (eUp ? .online : (self.isPidAlive("embedder") ? .loading : .offline))
                self.refreshLogTail()
            }
        }
    }

    public func refreshLogTail() {
        let path = logFile(selectedLogTab)
        guard let content = try? String(contentsOfFile: path, encoding: .utf8) else {
            self.logTailText = "No log file at \(path)"
            return
        }
        let lines = content.components(separatedBy: .newlines)
        self.logTailText = lines.suffix(60).joined(separator: "\n")
    }

    private func rotateLogIfNeeded(_ path: String) {
        if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
           let size = attrs[.size] as? NSNumber, size.intValue > 2_097_152 {
            try? FileManager.default.removeItem(atPath: path + ".1")
            try? FileManager.default.moveItem(atPath: path, toPath: path + ".1")
        }
    }

    public func startStack() {
        let py = expand(pythonPath)
        guard FileManager.default.isExecutableFile(atPath: py) else {
            statusMessage = "Python not found at \(py)"
            return
        }
        let logs = expand(logsDir)
        try? FileManager.default.createDirectory(atPath: logs, withIntermediateDirectories: true)

        if mainStatus == .offline {
            var args = ["-m", serverModule, "--host", "127.0.0.1", "--port", mainPort.trimmingCharacters(in: .whitespaces), "--model", expand(mainModel)]
            if serverModule == "mlx_vlm.server" {
                if !mainKVSize.isEmpty { args += ["--max-kv-size", mainKVSize] }
                if !kvBits.isEmpty { args += ["--kv-bits", kvBits] }
                if !thinkingBudget.isEmpty { args += ["--thinking-budget", thinkingBudget] }
                args += ["--max-num-seqs", "1"]
            }
            var env = ProcessInfo.processInfo.environment
            if apcEnabled && serverModule == "mlx_vlm.server" {
                env["APC_ENABLED"] = "1"
                env["APC_NUM_BLOCKS"] = "64"
            }
            if spawnServer(name: "server", python: py, args: args, env: env) {
                didStartMain = true
                mainStatus = .loading
            }
        }

        if routerEnabled && routerStatus == .offline {
            var rArgs = ["-m", serverModule, "--host", "127.0.0.1", "--port", routerPort.trimmingCharacters(in: .whitespaces), "--model", expand(routerModel)]
            if serverModule == "mlx_vlm.server" {
                if !routerKVSize.isEmpty { rArgs += ["--max-kv-size", routerKVSize] }
                rArgs += ["--max-num-seqs", "1"]
            }
            if spawnServer(name: "router", python: py, args: rArgs, env: ProcessInfo.processInfo.environment) {
                didStartRouter = true
                routerStatus = .loading
            }
        }
        if embedEnabled && embedderStatus == .offline {
            let emb = expand(embedModel)
            if !emb.isEmpty {
                let eArgs = ["-m", serverModule, "--host", "127.0.0.1", "--port", embedPort.trimmingCharacters(in: .whitespaces), "--embedding-model", emb]
                if spawnServer(name: "embedder", python: py, args: eArgs, env: ProcessInfo.processInfo.environment) {
                    didStartEmbedder = true
                    embedderStatus = .loading
                }
            }
        }
        statusMessage = "Starting servers..."
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.refreshStatus() }
    }

    private func spawnServer(name: String, python: String, args: [String], env: [String: String]) -> Bool {
        let logPath = logFile(name)
        rotateLogIfNeeded(logPath)
        FileManager.default.createFile(atPath: logPath, contents: nil)
        guard let handle = FileHandle(forWritingAtPath: logPath) else { return false }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: python)
        p.arguments = args
        p.environment = env
        p.standardOutput = handle
        p.standardError = handle
        do {
            try p.run()
            try? "\(p.processIdentifier)\n".write(toFile: pidFile(name), atomically: true, encoding: .utf8)
            return true
        } catch {
            statusMessage = "Failed to start \(name): \(error.localizedDescription)"
            return false
        }
    }

    public func stopStack(onlyIfStartedByApp: Bool = false) {
        if !onlyIfStartedByApp || didStartMain {
            stopServer(name: "server")
            didStartMain = false
        }
        if !onlyIfStartedByApp || didStartRouter {
            stopServer(name: "router")
            didStartRouter = false
        }
        if !onlyIfStartedByApp || didStartEmbedder {
            stopServer(name: "embedder")
            didStartEmbedder = false
        }
        statusMessage = "Stopped."
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.refreshStatus() }
    }

    private func stopServer(name: String) {
        let pf = pidFile(name)
        if let str = try? String(contentsOfFile: pf, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           let pid = Int32(str), pid > 0 {
            kill(pid, SIGTERM)
        }
        try? FileManager.default.removeItem(atPath: pf)
    }

    public func pickFolder(title: String, assign: @escaping (String) -> Void) {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            assign(url.path)
        }
    }

    public func pickFile(title: String, assign: @escaping (String) -> Void) {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            assign(url.path)
        }
    }
}
