import AppKit
import Combine
import Darwin
import Foundation

public enum ServerStatus: String {
    case offline = "Offline"
    case loading = "Loading..."
    case online = "Online"
    case failed = "Failed to load"  // the server answers, but its model did not load

    /// Reads a server's /health answer. Matches check_health in app/stack.py.
    static func health(_ body: Data) -> ServerStatus {
        guard let info = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return .online }
        if info["preload_in_progress"] as? Bool == true { return .loading }
        let failures = info["preload_failures"] as? [String: Any] ?? [:]
        let loaded = info["loaded_models"] as? [String: Any] ?? [:]
        // A failure is remembered until a restart, even if the model loaded later.
        return failures.keys.contains { loaded[$0] == nil } ? .failed : .online
    }
}

/// The context size to save and to start with, so an empty or mistyped field can't make the two differ.
func contextTokens(_ text: String, default fallback: Int) -> Int {
    Int(text.trimmingCharacters(in: .whitespaces)).flatMap { $0 >= 0 ? $0 : nil } ?? fallback
}

/// Engine answers stop at 2,048 tokens unless told otherwise; a quarter of the context lets answers run longer without crowding the prompt.
func mlxMaxTokensDefault(contextSize: String) -> Int? {
    guard let ctx = Int(contextSize.trimmingCharacters(in: .whitespaces)) else { return 8192 }
    let quarter = ctx / 4
    guard quarter >= 2048 else { return nil }
    return min(quarter, 8192)
}

/// The engine's answer limit for a "Longest answer" choice: "auto" or a number of tokens. Matches answer_limit in app/stack.py.
func mlxMaxTokens(choice: String, contextSize: String) -> Int? {
    guard let tokens = Int(choice), tokens > 0 else { return mlxMaxTokensDefault(contextSize: contextSize) }
    guard let ctx = Int(contextSize.trimmingCharacters(in: .whitespaces)), ctx > 1 else { return tokens }
    return min(tokens, ctx / 2)  // leave room for the question
}

/// What the main model can read at once: the chosen size, or with full context all it was built for. Matches main_context in app/stack.py.
func mainContext(size: String, full: Bool, model: String) -> Int {
    let chosen = contextTokens(size, default: 24576)
    guard full, let data = FileManager.default.contents(atPath: model + "/config.json"),
        let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return chosen }  // a Hugging Face name doesn't say
    return (info["text_config"] as? [String: Any] ?? info)["max_position_embeddings"] as? Int ?? chosen
}

/// Tokens read at a time with full context: the typed number, or a size this Mac's memory can take. Matches read_chunk in app/stack.py.
func readChunk(_ choice: String, memory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Int {
    if let tokens = Int(choice.trimmingCharacters(in: .whitespaces)), tokens > 0 { return tokens }
    // Measured at 16 GB: 2048 ran out of memory halfway, 512 read 250,000 tokens. The other steps are estimates.
    switch memory >> 30 {
    case ..<12: return 256
    case ..<24: return 512
    case ..<48: return 1024
    default: return 2048
    }
}

public struct StackProfile: Codable {
    public var mainModel: String
    public var mainPort: String
    public var mainKVSize: String
    public var kvBits: String
    public var thinkingBudget: String
    public var apcEnabled: Bool
    public var mainExtraFlags: String
    public var routerEnabled: Bool
    public var routerModel: String
    public var routerPort: String
    public var routerKVSize: String
    public var routerExtraFlags: String
    public var embedEnabled: Bool
    public var embedModel: String
    public var embedPort: String
    public var embedExtraFlags: String
    public var allowLAN: Bool
    public var extras: [ExtraModel]?  // absent in profiles saved before extra models
    public var maxTokens: String?  // absent in profiles saved before the longest answer setting
    public var fullContext: Bool?  // absent in profiles saved before full context, like the next one
    public var readChunkSize: String?
}

public final class ServerManager: ObservableObject {
    private var isHydratingConfig = false

    @Published public var pythonPath: String = UserDefaults.standard.string(forKey: "lai_python") ?? Engine.defaultPython {
        didSet { UserDefaults.standard.set(pythonPath, forKey: "lai_python") }
    }
    @Published public var serverModule: String = UserDefaults.standard.string(forKey: "lai_module") ?? "mlx_vlm.server" {
        didSet { UserDefaults.standard.set(serverModule, forKey: "lai_module") }
    }
    @Published public var logsDir: String = UserDefaults.standard.string(forKey: "lai_logs_dir") ?? "~/local-ai/logs" {
        didSet {
            UserDefaults.standard.set(logsDir, forKey: "lai_logs_dir")
            syncStackConfig()
        }
    }

    // Main
    @Published public var mainModel: String = UserDefaults.standard.string(forKey: "lai_main_model") ?? "~/local-ai/models/main-lm" {
        didSet {
            UserDefaults.standard.set(mainModel, forKey: "lai_main_model")
            syncStackConfig()
        }
    }
    @Published public var mainPort: String = UserDefaults.standard.string(forKey: "lai_main_port") ?? "8080" {
        didSet {
            UserDefaults.standard.set(mainPort, forKey: "lai_main_port")
            syncStackConfig()
        }
    }
    @Published public var mainKVSize: String = UserDefaults.standard.string(forKey: "lai_main_kv") ?? "24576" {
        didSet {
            UserDefaults.standard.set(mainKVSize, forKey: "lai_main_kv")
            syncStackConfig()
        }
    }
    @Published public var kvBits: String = UserDefaults.standard.string(forKey: "lai_kv_bits") ?? "4" {
        didSet {
            UserDefaults.standard.set(kvBits, forKey: "lai_kv_bits")
            syncStackConfig()
        }
    }
    @Published public var thinkingBudget: String = UserDefaults.standard.string(forKey: "lai_think") ?? "1024" {
        didSet {
            UserDefaults.standard.set(thinkingBudget, forKey: "lai_think")
            syncStackConfig()
        }
    }
    @Published public var maxTokens: String = UserDefaults.standard.string(forKey: "lai_max_tokens") ?? "auto" {
        didSet {
            UserDefaults.standard.set(maxTokens, forKey: "lai_max_tokens")
            syncStackConfig()
        }
    }
    @Published public var apcEnabled: Bool = UserDefaults.standard.object(forKey: "lai_apc") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(apcEnabled, forKey: "lai_apc")
            syncStackConfig()
        }
    }
    @Published public var fullContext: Bool = UserDefaults.standard.bool(forKey: "lai_full_context") {
        didSet {
            UserDefaults.standard.set(fullContext, forKey: "lai_full_context")
            syncStackConfig()
        }
    }
    /// Empty means automatic.
    @Published public var readChunkSize: String = UserDefaults.standard.string(forKey: "lai_read_chunk") ?? "" {
        didSet {
            UserDefaults.standard.set(readChunkSize, forKey: "lai_read_chunk")
            syncStackConfig()
        }
    }
    @Published public var mainExtraFlags: String = UserDefaults.standard.string(forKey: "lai_main_flags") ?? "" {
        didSet {
            UserDefaults.standard.set(mainExtraFlags, forKey: "lai_main_flags")
            syncStackConfig()
        }
    }

    // Router
    @Published public var routerEnabled: Bool = UserDefaults.standard.object(forKey: "lai_router_on") as? Bool ?? hasFolder("router") {
        didSet {
            UserDefaults.standard.set(routerEnabled, forKey: "lai_router_on")
            syncStackConfig()
        }
    }
    @Published public var routerModel: String = UserDefaults.standard.string(forKey: "lai_router_model") ?? "~/local-ai/models/router" {
        didSet {
            UserDefaults.standard.set(routerModel, forKey: "lai_router_model")
            syncStackConfig()
        }
    }
    @Published public var routerPort: String = UserDefaults.standard.string(forKey: "lai_router_port") ?? "8081" {
        didSet {
            UserDefaults.standard.set(routerPort, forKey: "lai_router_port")
            syncStackConfig()
        }
    }
    @Published public var routerKVSize: String = UserDefaults.standard.string(forKey: "lai_router_kv") ?? "8192" {
        didSet {
            UserDefaults.standard.set(routerKVSize, forKey: "lai_router_kv")
            syncStackConfig()
        }
    }
    @Published public var routerExtraFlags: String = UserDefaults.standard.string(forKey: "lai_router_flags") ?? "" {
        didSet {
            UserDefaults.standard.set(routerExtraFlags, forKey: "lai_router_flags")
            syncStackConfig()
        }
    }

    // Embedder
    @Published public var embedEnabled: Bool = UserDefaults.standard.object(forKey: "lai_embed_on") as? Bool ?? hasFolder("embedder") {
        didSet {
            UserDefaults.standard.set(embedEnabled, forKey: "lai_embed_on")
            syncStackConfig()
        }
    }
    @Published public var embedModel: String = UserDefaults.standard.string(forKey: "lai_embed_model") ?? "~/local-ai/models/embedder" {
        didSet {
            UserDefaults.standard.set(embedModel, forKey: "lai_embed_model")
            syncStackConfig()
        }
    }
    @Published public var embedPort: String = UserDefaults.standard.string(forKey: "lai_embed_port") ?? "8082" {
        didSet {
            UserDefaults.standard.set(embedPort, forKey: "lai_embed_port")
            syncStackConfig()
        }
    }
    @Published public var embedExtraFlags: String = UserDefaults.standard.string(forKey: "lai_embed_flags") ?? "" {
        didSet {
            UserDefaults.standard.set(embedExtraFlags, forKey: "lai_embed_flags")
            syncStackConfig()
        }
    }

    // Extra labelled models and saved presets
    @Published public var extras: [ExtraModel] = ServerManager.loadStored("lai_extras") ?? [] {
        didSet {
            ServerManager.store(extras, "lai_extras")
            syncStackConfig()
        }
    }
    @Published public var presets: [Preset] = ServerManager.initialPresets() {
        didSet { ServerManager.store(presets, "lai_presets") }
    }
    @Published public var extraStatus: [UUID: ServerStatus] = [:]
    var startedExtras: Set<UUID> = []

    // Lifecycle & Network
    @Published public var allowLAN: Bool = UserDefaults.standard.bool(forKey: "lai_allow_lan") {
        didSet {
            UserDefaults.standard.set(allowLAN, forKey: "lai_allow_lan")
            syncStackConfig()
        }
    }
    @Published public var autoStartOnLaunch: Bool = UserDefaults.standard.bool(forKey: "lai_auto_start") {
        didSet { UserDefaults.standard.set(autoStartOnLaunch, forKey: "lai_auto_start") }
    }
    @Published public var stopOnQuit: Bool = UserDefaults.standard.object(forKey: "lai_stop_quit") as? Bool ?? true {
        didSet { UserDefaults.standard.set(stopOnQuit, forKey: "lai_stop_quit") }
    }

    // Live State
    @Published public var mainStatus: ServerStatus = .offline
    @Published public var routerStatus: ServerStatus = .offline
    @Published public var embedderStatus: ServerStatus = .offline
    @Published private(set) var jobStatus: [Job: JobStatus] = [:]  // absent means the helper isn't running
    @Published public var statusMessage: String = ""
    @Published public var memorySummary: String = ""
    @Published public var selectedLogTab: String = "server"
    @Published public var logTailText: String = ""

    public var didStartMain: Bool = false
    public var didStartRouter: Bool = false
    public var didStartEmbedder: Bool = false
    private var pollTimer: Timer?
    private var stoppingPids: Set<Int32> = []  // stopped on purpose, so their exit is not a crash
    /// Why something didn't start, so a preset's own message can't hide it.
    var startProblem: String?

    var jobsPort = "8084"
    /// Models stopped from the menu bar. Not saved, so reopening the app makes them all available again.
    private var stoppedJobs: Set<Job> = []
    private var servedJobs: [Job: String] = [:]  // the folders the running helper was started with
    var findJobs: () -> [Job: String] = {
        ModelSetup.shared.rescan()
        return Dictionary(uniqueKeysWithValues: Job.helpers.compactMap { job in ModelSetup.shared.folder(for: job).map { (job, $0) } })
    }

    public var bindHost: String { allowLAN ? "0.0.0.0" : "127.0.0.1" }

    private var stackConfigURL: URL {
        if let custom = ProcessInfo.processInfo.environment["LOCAL_AI_CONFIG"], !custom.isEmpty {
            return URL(fileURLWithPath: expand(custom))
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/local-ai/stack.json")
    }

    static let shared = ServerManager()
    @Published private(set) var isQuitting = false
    private let stopping = DispatchGroup()

    public init() {
        loadStackConfigIfPresent()
        // Known before the first health check answers, so auto-start can't launch a second copy.
        if isAlive("server") { mainStatus = .loading }
        if isAlive("router") { routerStatus = .loading }
        if isAlive("embedder") { embedderStatus = .loading }
        for extra in extras where isAlive(extra.processName) { extraStatus[extra.id] = .loading }
        refreshStatus()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            self?.refreshStatus()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            startJobs()  // it loads no model until an app asks, so it doesn't wait for auto-start
            if autoStartOnLaunch { startStack() }
        }
    }

    private func loadStackConfigIfPresent() {
        let url = stackConfigURL
        guard let data = try? Data(contentsOf: url),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            (json["version"] as? Int) == 1
        else { return }
        isHydratingConfig = true
        defer {
            isHydratingConfig = false
            // Files from before extra flags were shared with start-ai get them now.
            if (json["main"] as? [String: Any])?["extra_flags"] == nil { syncStackConfig() }
        }

        if let lan = json["allow_lan"] as? Bool { allowLAN = lan }
        if let ctx = json["ctx"] as? Int { mainKVSize = String(ctx) }
        if let rCtx = json["router_ctx"] as? Int { routerKVSize = String(rCtx) }
        if let bits = json["kv_bits"] as? String { kvBits = bits } else if let bits = json["kv_bits"] as? Int { kvBits = String(bits) }
        if let think = json["thinking_budget"] as? String {
            thinkingBudget = think
        } else if let think = json["thinking_budget"] as? Int {
            thinkingBudget = String(think)
        }
        if let tokens = json["max_tokens"] as? String {
            maxTokens = tokens
        } else if let tokens = json["max_tokens"] as? Int {
            maxTokens = String(tokens)
        }
        if let apc = json["apc"] as? Bool { apcEnabled = apc }
        if let full = json["full_context"] as? Bool { fullContext = full }
        if let chunk = json["read_chunk"] { readChunkSize = Int("\(chunk)").map(String.init) ?? "" }
        if let logs = json["logs_dir"] as? String, !logs.isEmpty { logsDir = logs }

        if let main = json["main"] as? [String: Any] {
            if let port = main["port"] as? Int { mainPort = String(port) }
            if let model = main["model"] as? String, !model.isEmpty { mainModel = model }
            if let flags = main["extra_flags"] as? String { mainExtraFlags = flags }
        }
        if let router = json["router"] as? [String: Any] {
            if let on = router["enabled"] as? Bool { routerEnabled = on }
            if let port = router["port"] as? Int { routerPort = String(port) }
            if let model = router["model"] as? String, !model.isEmpty { routerModel = model }
            if let flags = router["extra_flags"] as? String { routerExtraFlags = flags }
        }
        if extras.isEmpty, let saved = json["extra"] as? [[String: Any]] {
            extras = saved.compactMap {
                guard let label = $0["label"] as? String, let model = $0["model"] as? String,
                    let port = $0["port"] as? Int
                else { return nil }
                return ExtraModel(label: label, model: model, port: String(port))
            }
        }
        if let emb = json["embedder"] as? [String: Any] {
            if let on = emb["enabled"] as? Bool { embedEnabled = on }
            if let port = emb["port"] as? Int { embedPort = String(port) }
            if let model = emb["model"] as? String, !model.isEmpty { embedModel = model }
            if let flags = emb["extra_flags"] as? String { embedExtraFlags = flags }
        }
    }

    private func syncStackConfig() {
        guard !isHydratingConfig else { return }
        let url = stackConfigURL
        var json: [String: Any] = [:]
        if let data = try? Data(contentsOf: url),
            let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            json = existing
        }
        json["version"] = 1
        if json["backend"] == nil { json["backend"] = "auto" }
        json["allow_lan"] = allowLAN
        json["ctx"] = contextTokens(mainKVSize, default: 24576)
        json["router_ctx"] = contextTokens(routerKVSize, default: 8192)
        json["kv_bits"] = kvBits.trimmingCharacters(in: .whitespaces)
        json["thinking_budget"] = thinkingBudget.trimmingCharacters(in: .whitespaces)
        json["max_tokens"] = maxTokens
        json["apc"] = apcEnabled
        json["full_context"] = fullContext
        let chunk = Int(readChunkSize.trimmingCharacters(in: .whitespaces)) ?? 0
        json["read_chunk"] = chunk > 0 ? String(chunk) : "auto"
        json["logs_dir"] = expand(logsDir)

        var mainDict = (json["main"] as? [String: Any]) ?? [:]
        mainDict["enabled"] = true
        mainDict["port"] = Int(mainPort.trimmingCharacters(in: .whitespaces)) ?? 8080
        mainDict["model"] = expand(mainModel)
        mainDict["extra_flags"] = mainExtraFlags
        json["main"] = mainDict

        var routerDict = (json["router"] as? [String: Any]) ?? [:]
        routerDict["enabled"] = routerEnabled
        routerDict["port"] = Int(routerPort.trimmingCharacters(in: .whitespaces)) ?? 8081
        routerDict["model"] = expand(routerModel)
        routerDict["extra_flags"] = routerExtraFlags
        json["router"] = routerDict

        var embDict = (json["embedder"] as? [String: Any]) ?? [:]
        embDict["enabled"] = embedEnabled
        embDict["port"] = Int(embedPort.trimmingCharacters(in: .whitespaces)) ?? 8082
        embDict["model"] = expand(embedModel)
        embDict["extra_flags"] = embedExtraFlags
        json["embedder"] = embDict
        json["extra"] = extras.map {
            ["label": $0.label, "model": expand($0.model), "port": Int($0.port) ?? 0] as [String: Any]
        }

        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoded = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
            let tmp = url.appendingPathExtension("tmp")
            try encoded.write(to: tmp, options: .atomic)
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
            } else {
                try FileManager.default.moveItem(at: tmp, to: url)
            }
        } catch {
            // Non-fatal; UserDefaults remains the fallback store
        }
    }

    public func expand(_ value: String) -> String {
        let t = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasPrefix("~") ? (t as NSString).expandingTildeInPath : t
    }

    private func pidFile(_ name: String) -> String { expand(logsDir) + "/\(name).pid" }
    private func logFile(_ name: String) -> String { expand(logsDir) + "/\(name).log" }

    // A process younger than its PID file means the number was reused by something else.
    private func isOurProcess(_ pid: Int32, pidFile path: String) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
            let written = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        else { return false }
        return Double(info.pbi_start_tvsec) <= written.timeIntervalSince1970 + 5
    }

    private func readPid(_ path: String) -> Int32? {
        (try? String(contentsOfFile: path, encoding: .utf8)).flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    var isServerAlive: Bool { isAlive("server") }

    func isAlive(_ name: String) -> Bool {
        guard let pid = readPid(pidFile(name)), pid > 0 else { return false }
        return isOurProcess(pid, pidFile: pidFile(name))
    }

    /// Nil if nothing healthy answers.
    func checkHealth(port: String) async -> ServerStatus? {
        guard let url = URL(string: "http://127.0.0.1:\(port.trimmingCharacters(in: .whitespaces))/health") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 1.2)
        req.httpMethod = "GET"
        guard let (body, resp) = try? await URLSession.shared.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return ServerStatus.health(body)
    }

    public func localIPAddress() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let addr = ptr.pointee
            guard addr.ifa_addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: addr.ifa_name)
            guard name.hasPrefix("en") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(addr.ifa_addr, socklen_t(addr.ifa_addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            let ip = String(cString: host)
            if !ip.isEmpty && ip != "127.0.0.1" { return ip }
        }
        return nil
    }

    private func readMemorySummary() -> String {
        let total = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let res = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard res == KERN_SUCCESS else { return String(format: "%.0f GB RAM", total) }
        let pageSize = Double(vm_kernel_page_size)
        let usedBytes = Double(stats.active_count + stats.wire_count + stats.compressor_page_count) * pageSize
        return String(format: "RAM: %.1f / %.0f GB", usedBytes / 1_073_741_824.0, total)
    }

    public func refreshStatus() {
        refreshJobs()
        let mPort = mainPort
        let rPort = routerPort
        let rOn = routerEnabled
        let ePort = embedPort
        let eOn = embedEnabled
        let mem = readMemorySummary()
        let extraList = extras
        Task {
            let mUp = await checkHealth(port: mPort)
            let rUp = rOn ? await checkHealth(port: rPort) : nil
            let eUp = eOn ? await checkHealth(port: ePort) : nil
            var up: [UUID: ServerStatus] = [:]
            for extra in extraList { up[extra.id] = await checkHealth(port: extra.port) }
            let upExtras = up
            await MainActor.run {
                self.extraStatus = Dictionary(
                    uniqueKeysWithValues: extraList.map {
                        ($0.id, upExtras[$0.id] ?? (self.isAlive($0.processName) ? .loading : .offline))
                    })
                self.mainStatus = mUp ?? (self.isAlive("server") ? .loading : .offline)
                self.routerStatus = !rOn ? .offline : (rUp ?? (self.isAlive("router") ? .loading : .offline))
                self.embedderStatus = !eOn ? .offline : (eUp ?? (self.isAlive("embedder") ? .loading : .offline))
                self.memorySummary = mem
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
        self.logTailText = content.components(separatedBy: .newlines).suffix(60).joined(separator: "\n")
    }

    public func clearCurrentLog() {
        let path = logFile(selectedLogTab)
        truncate(path, 0)  // in place: replacing the file would cut off the server still writing to it
        refreshLogTail()
        statusMessage = "Cleared \(selectedLogTab).log"
    }

    public func openLogsInFinder() {
        let dir = expand(logsDir)
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(URL(fileURLWithPath: dir))
    }

    private func rotateLogIfNeeded(_ path: String) {
        if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
            let size = attrs[.size] as? NSNumber, size.intValue > 2_097_152
        {
            try? FileManager.default.removeItem(atPath: path + ".1")
            try? FileManager.default.moveItem(atPath: path, toPath: path + ".1")
        }
    }

    private func splitFlags(_ raw: String) -> [String] {
        raw.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }

    /// The helpers are off until someone adds a model for them, so a new Mac doesn't try to start what it doesn't have.
    private static func hasFolder(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: ("~/local-ai/models/\(name)" as NSString).expandingTildeInPath)
    }

    func reportProblem(_ text: String) {
        startProblem = text
        statusMessage = text
    }

    /// True, with a message, if another enabled server or the helper for other apps is set to this port.
    private func portTaken(_ port: String, by name: String) -> Bool {
        let ports = [("Main", mainPort)] + (routerEnabled ? [("Router", routerPort)] : []) + (embedEnabled ? [("Embedder", embedPort)] : [])
        let wanted = port.trimmingCharacters(in: .whitespaces)
        guard
            let other = (ports + [("Pictures, voice and reading", jobsPort)]).first(where: {
                $0.0 != name && $0.1.trimmingCharacters(in: .whitespaces) == wanted
            })
        else { return false }
        reportProblem("\(name) not started: port \(wanted) is also used by \(other.0). Change one in Settings.")
        return true
    }

    /// Nil, with a message, if nothing can run yet.
    func python() -> String? {
        let py = expand(pythonPath)
        if FileManager.default.isExecutableFile(atPath: py) { return py }
        reportProblem(
            pythonPath == Engine.defaultPython
                ? "Nothing is set up yet. Open Models and click Set Up."
                : "Python not found at \(py). Check Settings → Runtime.")
        return nil
    }

    var needsSetup: Bool { isMissing(mainModel) }

    /// Only a path can be checked; anything else is a Hugging Face name.
    private func isMissing(_ model: String) -> Bool {
        expand(model).isEmpty || expand(model).hasPrefix("/") && !FileManager.default.fileExists(atPath: expand(model))
    }

    public func startMain() {
        guard let py = python() else { return }
        try? FileManager.default.createDirectory(atPath: expand(logsDir), withIntermediateDirectories: true)
        guard mainStatus == .offline, !portTaken(mainPort, by: "Main") else { return }
        guard !isMissing(mainModel) else {
            reportProblem("The main model is missing. Open Models and set one up.")
            return
        }
        var args = [
            "-m", serverModule, "--host", bindHost, "--port", mainPort.trimmingCharacters(in: .whitespaces), "--model", expand(mainModel),
        ]
        let context = mainContext(size: mainKVSize, full: fullContext, model: expand(mainModel))
        if serverModule == "mlx_vlm.server" {
            args += ["--max-kv-size", String(context)]
            if !kvBits.isEmpty { args += ["--kv-bits", kvBits] }
            if !thinkingBudget.isEmpty { args += ["--thinking-budget", thinkingBudget] }
            args += ["--max-num-seqs", "1"]
            if fullContext { args += ["--prefill-step-size", String(readChunk(readChunkSize))] }
        }
        args += splitFlags(mainExtraFlags)
        var env = ProcessInfo.processInfo.environment
        // The engine gives up after 10 minutes, and a long text can take longer to read.
        if fullContext, env["MLX_VLM_TOKEN_QUEUE_TIMEOUT"] == nil { env["MLX_VLM_TOKEN_QUEUE_TIMEOUT"] = "7200" }
        // With full context, its memory check refuses long texts before reading them.
        if apcEnabled && !fullContext && serverModule == "mlx_vlm.server" {
            env["APC_ENABLED"] = "1"
            env["APC_NUM_BLOCKS"] = "64"
            // Qwen's template drops the 4-token empty think block from past turns, so save the cache before it.
            env["APC_CHECKPOINT_GUARD_TOKENS"] = "4"
            // Per model setup; the engine's own default is 20.
            env["APC_DISK_MAX_GB"] = "5"
            // Half as many in-between saves as the engine's 2048: less written to disk, just as fast.
            env["APC_CHECKPOINT_INTERVAL_TOKENS"] = "4096"
        }
        if serverModule == "mlx_vlm.server", maxTokens != "auto" || env["MLX_VLM_MAX_TOKENS"] == nil,
            let limit = mlxMaxTokens(choice: maxTokens, contextSize: String(context))
        {
            env["MLX_VLM_MAX_TOKENS"] = String(limit)
        }
        if spawnServer(name: "server", python: py, args: args, env: env) {
            didStartMain = true
            mainStatus = .loading
            statusMessage = "Starting Main (:\(mainPort))..."
        }
    }

    public func stopMain() {
        stopServer(name: "server")
        didStartMain = false
        mainStatus = .offline
    }

    public func startRouter() {
        guard let py = python() else { return }
        try? FileManager.default.createDirectory(atPath: expand(logsDir), withIntermediateDirectories: true)
        guard routerEnabled && routerStatus == .offline, !portTaken(routerPort, by: "Router") else { return }
        guard !isMissing(routerModel) else {
            reportProblem("The router's model is missing. Choose one in Settings → Router, or turn it off.")
            return
        }
        // A reranker loaded with --model is loaded a second time by /v1/rerank.
        let isReranker =
            serverModule == "mlx_vlm.server"
            && (expand(routerModel) as NSString).lastPathComponent.lowercased().contains("reranker")
        var args = [
            "-m", serverModule, "--host", bindHost, "--port", routerPort.trimmingCharacters(in: .whitespaces),
            isReranker ? "--reranker-model" : "--model", expand(routerModel),
        ]
        if serverModule == "mlx_vlm.server" {
            args += ["--max-kv-size", String(contextTokens(routerKVSize, default: 8192))]
            args += ["--max-num-seqs", "1"]
        }
        args += splitFlags(routerExtraFlags)
        if spawnServer(name: "router", python: py, args: args, env: ProcessInfo.processInfo.environment) {
            didStartRouter = true
            routerStatus = .loading
            statusMessage = "Starting Router (:\(routerPort))..."
        }
    }

    public func stopRouter() {
        stopServer(name: "router")
        didStartRouter = false
        routerStatus = .offline
    }

    public func startEmbedder() {
        guard let py = python() else { return }
        try? FileManager.default.createDirectory(atPath: expand(logsDir), withIntermediateDirectories: true)
        let emb = expand(embedModel)
        guard embedEnabled && embedderStatus == .offline, !portTaken(embedPort, by: "Embedder") else { return }
        guard !isMissing(emb) else {
            reportProblem("The embedder's model is missing. Choose one in Settings → Embedder, or turn it off.")
            return
        }
        var args = [
            "-m", serverModule, "--host", bindHost, "--port", embedPort.trimmingCharacters(in: .whitespaces), "--embedding-model", emb,
        ]
        args += splitFlags(embedExtraFlags)
        if spawnServer(name: "embedder", python: py, args: args, env: ProcessInfo.processInfo.environment) {
            didStartEmbedder = true
            embedderStatus = .loading
            statusMessage = "Starting Embedder (:\(embedPort))..."
        }
    }

    public func stopEmbedder() {
        stopServer(name: "embedder")
        didStartEmbedder = false
        embedderStatus = .offline
    }

    /// Lets other apps use the set-up picture, voice, transcription and reading models on port 8084. It holds no model until one of them is asked for.
    func startJobs() {
        let py = expand(pythonPath)
        let script = Engine.script("jobs_server.py")
        stopServer(name: "jobs", sync: true)
        servedJobs = [:]
        jobStatus = [:]
        let models = findJobs()
        guard !stoppedJobs.isSuperset(of: models.keys), FileManager.default.isExecutableFile(atPath: py),
            FileManager.default.fileExists(atPath: script)
        else { return }
        try? FileManager.default.createDirectory(atPath: expand(logsDir), withIntermediateDirectories: true)
        let jobs = Job.helpers.filter { models[$0] != nil }
        let off = jobs.filter(stoppedJobs.contains).map(\.rawValue).joined(separator: ",")
        guard
            spawnServer(
                name: "jobs", python: py,
                args: [script, jobsPort] + jobs.map { "\($0.rawValue)=\(models[$0] ?? "")" } + (off.isEmpty ? [] : ["off=\(off)"]),
                // A cache file written next to the script would break the app's signature.
                env: ProcessInfo.processInfo.environment.merging(["PYTHONDONTWRITEBYTECODE": "1"]) { $1 })
        else { return }
        servedJobs = models
        for job in jobs { jobStatus[job] = stoppedJobs.contains(job) ? .stopped : .starting }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.refreshJobs() }
    }

    /// Lets other apps use this model again. A running helper is kept, so another model's work isn't cut off.
    func startJob(_ job: Job) {
        guard python() != nil else { return }
        stoppedJobs.remove(job)
        statusMessage = ""  // "Stopped." would no longer be true
        if isAlive("jobs"), let folder = servedJobs[job], folder == findJobs()[job] { refreshJobs() } else { startJobs() }
    }

    func stopJob(_ job: Job) {
        stoppedJobs.insert(job)
        if jobStatus[job] != nil { jobStatus[job] = .stopped }
        refreshJobs()
    }

    /// Shows what the helper reports, and tells it about any model that was stopped or started here since.
    private func refreshJobs() {
        guard isAlive("jobs") else {
            if !jobStatus.isEmpty { jobStatus = [:] }
            return
        }
        Task { @MainActor in
            let reported = await reportedJobs()
            var latest: [Job: JobStatus] = [:]
            var changed: [Job] = []
            for job in servedJobs.keys {
                let state = reported[job] ?? .starting
                let stopped = stoppedJobs.contains(job)
                if reported[job] != nil, (state == .stopped) != stopped { changed.append(job) }
                latest[job] = stopped ? .stopped : state == .stopped ? .starting : state
            }
            if jobStatus != latest { jobStatus = latest }
            for job in changed { await switchJob(job, on: !stoppedJobs.contains(job)) }
        }
    }

    func reportedJobs() async -> [Job: JobStatus] {
        guard let url = URL(string: "http://127.0.0.1:\(jobsPort)/health"),
            let (data, _) = try? await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 1.2)),
            let models = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["models"] as? [String: String]
        else { return [:] }
        return Dictionary(
            uniqueKeysWithValues: models.compactMap { kind, state in
                Job(rawValue: kind).flatMap { job in JobStatus(rawValue: state).map { (job, $0) } }
            })
    }

    @MainActor private func switchJob(_ job: Job, on: Bool) async {
        guard let url = URL(string: "http://127.0.0.1:\(jobsPort)/v1/models/\(job.rawValue)") else { return }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.httpBody = Data("{\"enabled\": \(on)}".utf8)
        guard let (data, _) = try? await URLSession.shared.data(for: request),  // if it fails, the next refresh tries again
            let state = (try? JSONSerialization.jsonObject(with: data) as? [String: String])?["state"].flatMap(JobStatus.init),
            servedJobs[job] != nil, stoppedJobs.contains(job) != on
        else { return }
        jobStatus[job] = state
    }

    public func startStack() {
        statusMessage = "Starting enabled servers..."  // first, so a problem below replaces it
        startMain()
        if routerEnabled { startRouter() }
        if embedEnabled { startEmbedder() }
        extras.forEach { startExtra($0) }
        stoppedJobs = []
        // Restarting a helper that already has every model would cut off work it is doing.
        if isAlive("jobs"), servedJobs == findJobs() { refreshJobs() } else { startJobs() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.refreshStatus() }
    }

    public func stopStack(onlyIfStartedByApp: Bool = false, wait: Bool = false) {
        let sync = wait
        stopServer(name: "jobs", sync: sync)
        stoppedJobs = Set(Job.helpers)
        servedJobs = [:]
        jobStatus = [:]
        for extra in extras where !onlyIfStartedByApp || startedExtras.contains(extra.id) { stopExtra(extra, sync: sync) }
        if !onlyIfStartedByApp || didStartMain {
            stopServer(name: "server", sync: sync)
            didStartMain = false
            mainStatus = .offline
        }
        if !onlyIfStartedByApp || didStartRouter {
            stopServer(name: "router", sync: sync)
            didStartRouter = false
            routerStatus = .offline
        }
        if !onlyIfStartedByApp || didStartEmbedder {
            stopServer(name: "embedder", sync: sync)
            didStartEmbedder = false
            embedderStatus = .offline
        }
        statusMessage = "Stopped."
        if !sync {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.refreshStatus() }
        }
    }

    /// Calls `done` once every server this app started, or was already stopping, has exited.
    func stopForQuit(done: @escaping () -> Void) {
        isQuitting = true
        stopStack(onlyIfStartedByApp: true)
        statusMessage = "Stopping servers before quitting…"
        stopping.notify(queue: .global(), execute: done)
    }

    public func applyPreset(_ mode: String) {
        if mode != "max", isMissing(routerModel) || isMissing(embedModel) {
            reportProblem("This preset also needs a router and an embedder model. Choose them in Settings first.")
            return
        }
        startProblem = nil
        switch mode {
        case "full":
            routerEnabled = true
            embedEnabled = true
            mainKVSize = "24576"
            fullContext = false
            startStack()
            statusMessage = startProblem ?? "Preset: Full 3-Port Stack"
        case "light":
            routerEnabled = true
            embedEnabled = true
            stopMain()
            startRouter()
            startEmbedder()
            statusMessage = startProblem ?? "Preset: Light Mode (Router + Embedder)"
        case "max":
            routerEnabled = false
            embedEnabled = false
            mainKVSize = "32768"
            fullContext = false
            stopRouter()
            stopEmbedder()
            startMain()
            statusMessage = startProblem ?? "Preset: Main Only (32K KV)"
        default:
            break
        }
    }

    func spawnServer(name: String, python: String, args: [String], env: [String: String]) -> Bool {
        guard !isQuitting else { return false }
        let logPath = logFile(name)
        rotateLogIfNeeded(logPath)
        // Append, so a cleared log restarts at the top and a crash stays readable after a restart.
        let descriptor = open(logPath, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else {
            reportProblem("Cannot write \(logPath)")
            return false
        }
        let handle = FileHandle(fileDescriptor: descriptor)
        defer { try? handle.close() }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: python)
        // mlx_vlm lets any website call it, so it is only started through the wrapper that removes that.
        var arguments = args
        if args.starts(with: ["-m", "mlx_vlm.server"]) {
            let wrapper = Engine.script("mlx_server.py")
            guard FileManager.default.fileExists(atPath: wrapper) else {
                reportProblem("Not starting \(name): \(wrapper) is missing. Download Local AI again.")
                return false
            }
            arguments.replaceSubrange(0..<2, with: [wrapper])
        }
        p.arguments = arguments
        p.environment = env
        p.standardOutput = handle
        p.standardError = handle
        let pf = pidFile(name)
        p.terminationHandler = { [weak self] ended in
            DispatchQueue.main.async {
                guard let self else { return }
                let onPurpose = self.stoppingPids.remove(ended.processIdentifier) != nil
                // A quick restart has already recorded a newer process; leave its state alone.
                if let current = self.readPid(pf), current != ended.processIdentifier { return }
                switch name {
                case "server": self.didStartMain = false
                case "router": self.didStartRouter = false
                case "embedder": self.didStartEmbedder = false
                default: break
                }
                // SIGTERM is how stop-ai stops a server.
                let terminated = ended.terminationReason == .uncaughtSignal && ended.terminationStatus == SIGTERM
                if !onPurpose, !terminated, ended.terminationReason == .uncaughtSignal || ended.terminationStatus != 0 {
                    self.statusMessage = "The \(name) stopped unexpectedly. Look at its log in Logs."
                }
                self.refreshStatus()
            }
        }
        do {
            try p.run()
            try? "\(p.processIdentifier)\n".write(toFile: pf, atomically: true, encoding: .utf8)
            return true
        } catch {
            reportProblem("Failed to start \(name): \(error.localizedDescription)")
            return false
        }
    }

    func stopServer(name: String, sync: Bool = false) {
        let pf = pidFile(name)
        guard let pid = readPid(pf), pid > 0, isOurProcess(pid, pidFile: pf) else {
            try? FileManager.default.removeItem(atPath: pf)
            return
        }
        stoppingPids.insert(pid)
        let terminate = {
            kill(pid, SIGTERM)
            for _ in 0..<30 {
                if kill(pid, 0) != 0 { break }
                usleep(100_000)
            }
            if kill(pid, 0) == 0 {
                kill(pid, SIGKILL)
                for _ in 0..<20 where kill(pid, 0) == 0 { usleep(100_000) }
            }
            // The server may have been started again while this one was shutting down.
            if self.readPid(pf) == pid { try? FileManager.default.removeItem(atPath: pf) }
        }
        if sync {
            terminate()
        } else {
            DispatchQueue.global(qos: .userInitiated).async(group: stopping, execute: terminate)
        }
    }

    public func pickFolder(title: String, assign: @escaping (String) -> Void) {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { assign(url.path) }
    }

    public func pickFile(title: String, assign: @escaping (String) -> Void) {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { assign(url.path) }
    }
}
