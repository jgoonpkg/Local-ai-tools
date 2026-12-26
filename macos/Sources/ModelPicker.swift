import Metal
import SwiftUI

struct CatalogModel: Identifiable {
    let repo: String
    let revision: String
    let name: String
    let note: String
    let bytes: Int64  // whole download
    let weights: Int64  // *.safetensors only, used to recognise a folder that already holds this model
    var job = Job.chat

    var id: String { repo }
    var folder: String { String(repo.split(separator: "/").last ?? "model") }
}

enum ModelFit {
    case good, tight, tooBig
}

struct Hardware {
    let chip: String
    let memory: Int64
    let gpuLimit: Int64

    static let current: Hardware = {
        let memory = Int64(ProcessInfo.processInfo.physicalMemory)
        let gpu = MTLCreateSystemDefaultDevice()
        return Hardware(
            chip: gpu?.name ?? "Unknown chip", memory: memory,
            gpuLimit: gpu.map { Int64($0.recommendedMaxWorkingSetSize) } ?? memory * 2 / 3)
    }()

    /// An estimate: weights, plus 10% and 2 GB for the conversation and the server itself.
    static func needed(_ model: CatalogModel) -> Int64 { model.bytes * 11 / 10 + 2_000_000_000 }

    func fit(_ model: CatalogModel) -> ModelFit {
        let needed = Self.needed(model)
        if needed > gpuLimit { return .tooBig }
        return needed <= memory * 6 / 10 ? .good : .tight  // leaves room for other apps
    }

    func recommended(for job: Job = .chat) -> CatalogModel? { CatalogModel.all.first { $0.job == job && fit($0) == .good } }
}

extension CatalogModel {
    /// Best first: the first one that fits is recommended. Sizes and revisions come from Hugging Face.
    static let all: [CatalogModel] = [
        .init(
            repo: "mlx-community/Qwen3.5-122B-A10B-4bit", revision: "e9c67b0889", name: "Qwen3.5 122B",
            note: "The most capable here, for Macs with a lot of memory", bytes: 69_620_619_709, weights: 69_593_636_939),
        .init(
            repo: "mlx-community/Qwen3.5-35B-A3B-4bit", revision: "1e20fd8d42", name: "Qwen3.5 35B",
            note: "Strong, and quick for its size", bytes: 20_418_624_545, weights: 20_391_679_439),
        .init(
            repo: "mlx-community/Qwen3.5-27B-4bit", revision: "45797d2985", name: "Qwen3.5 27B",
            note: "Strong, but slower", bytes: 16_081_494_361, weights: 16_054_546_159),
        .init(
            repo: "mlx-community/gemma-4-26b-a4b-it-4bit", revision: "0d77464eeb", name: "Gemma 4 26B",
            note: "Google's model, quick for its size", bytes: 15_373_588_575, weights: 15_341_205_776),
        .init(
            repo: "mlx-community/Qwen3.5-9B-4bit", revision: "8b2b98c00a", name: "Qwen3.5 9B",
            note: "Good all-rounder for 16 GB Macs", bytes: 5_977_073_303, weights: 5_950_221_072),
        .init(
            repo: "mlx-community/gemma-4-e4b-it-4bit", revision: "475b9088d2", name: "Gemma 4 E4B",
            note: "Google's smaller model", bytes: 5_179_241_512, weights: 5_146_800_534),
        .init(
            repo: "mlx-community/Qwen3.5-4B-4bit", revision: "0e7ffd5c62", name: "Qwen3.5 4B",
            note: "Faster and lighter than 9B", bytes: 3_061_130_647, weights: 3_034_300_695),
        .init(
            repo: "mlx-community/gemma-4-e2b-it-4bit", revision: "2387675275", name: "Gemma 4 E2B",
            note: "Google's smallest", bytes: 3_583_088_661, weights: 3_550_670_554),
        .init(
            repo: "mlx-community/Qwen3.5-2B-4bit", revision: "674aaa7240", name: "Qwen3.5 2B",
            note: "For 8 GB Macs and simple tasks", bytes: 1_749_081_927, weights: 1_722_271_785),
        .init(
            repo: "mlx-community/Qwen3.5-0.8B-4bit", revision: "da28692b5f", name: "Qwen3.5 0.8B",
            note: "Tiny: quick, but often wrong", bytes: 652_029_391, weights: 625_229_487),
        // The jobs below each list a model that runs without installing anything else.
        .init(
            repo: "mlx-community/FLUX.2-Klein-4B-4bit", revision: "1cebb9b45c", name: "FLUX.2 Klein",
            note: "Turns a description into a picture", bytes: 4_619_708_418, weights: 4_608_176_543, job: .images),
        .init(
            repo: "mlx-community/parakeet-tdt-0.6b-v3", revision: "ed2b7e8c15", name: "Parakeet",
            note: "Turns recordings into text", bytes: 2_509_044_141, weights: 2_508_288_736, job: .transcribe),
        .init(
            repo: "mlx-community/Qwen3-TTS-12Hz-1.7B-CustomVoice-4bit", revision: "f35faf19b0", name: "Qwen3 Voice",
            note: "Reads your text aloud", bytes: 2_312_059_416, weights: 2_307_519_951, job: .speak),
        .init(
            repo: "mlx-community/GLM-OCR-4bit", revision: "97f5875069", name: "GLM OCR",
            note: "Gets the text out of photos, scans and PDFs", bytes: 1_254_097_532, weights: 1_247_191_941, job: .read),
    ]

    #if DEBUG
        static let selfCheck: Void = {
            func pick(_ gigabytes: Int64, gpu: Int64) -> String? {
                Hardware(chip: "", memory: gigabytes << 30, gpuLimit: gpu << 30).recommended()?.name
            }
            assert(pick(8, gpu: 5) == "Qwen3.5 2B")
            assert(pick(16, gpu: 11) == "Qwen3.5 9B")
            assert(pick(32, gpu: 21) == "Qwen3.5 27B")
            assert(pick(128, gpu: 96) == "Qwen3.5 122B")
            assert(pick(2, gpu: 1) == nil)
            assert(Set(all.map(\.folder)).count == all.count)
            assert(Job.allCases.allSatisfy { job in all.contains { $0.job == job } })
        }()
    #endif
}

/// Downloads a model. A chat model also becomes the main model and has to prove that it answers.
final class ModelSetup: ObservableObject {
    static let shared = ModelSetup()

    @Published private(set) var busy: String?  // repo being set up
    @Published private(set) var progress: Double?
    @Published private(set) var message = ""
    @Published private(set) var installed: [String: String] = [:]  // repo: folder
    @Published private(set) var unfinished: [String: String] = [:]  // repo: folder of a stopped download

    private let manager = ServerManager.shared
    private var download: Process?
    private var cancelled = false
    private var modelsDir: URL { URL(fileURLWithPath: manager.expand("~/local-ai/models")) }

    func rescan() {
        let files = FileManager.default
        let folders = ((try? files.contentsOfDirectory(at: modelsDir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension != "partial" }
            .sorted { $0.path < $1.path }
        var found: [String: String] = [:]
        for folder in folders {
            guard let model = CatalogModel.all.first(where: { Self.holds(folder, $0) }) else { continue }
            // The one in use wins over a second copy.
            if found[model.repo] == nil || isMain(folder.path) { found[model.repo] = folder.path }
        }
        installed = found
        unfinished = Dictionary(
            uniqueKeysWithValues: CatalogModel.all.compactMap { model in
                let partial = modelsDir.appendingPathComponent(model.folder + ".partial").path
                return files.fileExists(atPath: partial) ? (model.repo, partial) : nil
            })
    }

    func folder(for job: Job) -> String? {
        CatalogModel.all.lazy.filter { $0.job == job }.compactMap { self.installed[$0.repo] }.first
    }

    /// The catalogue name when the folder is recognised, otherwise the folder's own name.
    var mainName: String {
        let repo = installed.first { isMain($0.value) }?.key
        let path = manager.expand(manager.mainModel)
        guard !path.hasPrefix("/") || FileManager.default.fileExists(atPath: path) else { return "No model set up yet" }
        return CatalogModel.all.first { $0.repo == repo }?.name ?? (path as NSString).lastPathComponent
    }

    func isMain(_ folder: String) -> Bool { real(folder) == real(manager.mainModel) }

    /// Image and voice models keep some weights in subfolders. Other revisions differ by a few bytes of metadata.
    private static func holds(_ folder: URL, _ model: CatalogModel) -> Bool {
        let options: FileManager.DirectoryEnumerationOptions = model.job == .chat ? .skipsSubdirectoryDescendants : []
        let files = FileManager.default.enumerator(
            at: folder.resolvingSymlinksInPath(), includingPropertiesForKeys: [.fileSizeKey], options: options)
        var size: Int64 = 0
        for case let file as URL in files ?? .init() where file.pathExtension == "safetensors" {
            size += Int64((try? file.resolvingSymlinksInPath().resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        return abs(size - model.weights) < model.weights / 1000
    }

    @MainActor func setUp(_ model: CatalogModel) async {
        guard busy == nil, !manager.isQuitting else { return }
        busy = model.repo
        cancelled = false
        defer {
            busy = nil
            progress = nil
            download = nil
            rescan()
        }
        do {
            rescan()
            try await installEngine(for: model)
            let folder = if let existing = installed[model.repo] { existing } else { try await fetch(model) }
            if model.job == .chat {
                try await use(folder, model)
            } else {
                message = "\(model.name) is ready."
                if model.job != .chat { manager.startJobs() }
            }
        } catch {
            message = cancelled ? "Download stopped. Set up again to continue where it left off." : error.localizedDescription
        }
    }

    /// The folder that removing this model would move to the Trash. Nil while the router, embedder or another extra server uses it.
    func removable(_ model: CatalogModel) -> String? {
        guard let path = installed[model.repo] ?? unfinished[model.repo] else { return nil }
        // A link is followed, because removing only the link would free nothing. A folder kept elsewhere is left alone.
        let folder = real(path)
        guard (folder as NSString).deletingLastPathComponent == real(modelsDir.path) else { return nil }
        let used = [manager.routerModel, manager.embedModel] + manager.extras.map(\.model)
        return used.contains { real($0) == folder } ? nil : folder
    }

    /// Compared as text: two URLs for one folder can differ by a trailing slash.
    private func real(_ path: String) -> String {
        URL(fileURLWithPath: manager.expand(path)).resolvingSymlinksInPath().path
    }

    /// The model in use is stopped first, and another chat model on this Mac takes its place.
    @MainActor func remove(_ model: CatalogModel) {
        rescan()
        guard busy == nil, let folder = removable(model) else { return }
        let wasMain = isMain(folder)
        let wasRunning = manager.isServerAlive
        if model.job != .chat { manager.stopServer(name: "jobs", sync: true) }
        if wasMain { stopMain() }
        do {
            try FileManager.default.trashItem(at: URL(fileURLWithPath: folder), resultingItemURL: nil)
            rescan()
            message = "\(model.name) is in the Trash. Empty the Trash to free the space."
            if wasMain {
                let next = CatalogModel.all.first { $0.job == .chat && installed[$0.repo] != nil && Hardware.current.fit($0) != .tooBig }
                if let next, let path = installed[next.repo] {
                    manager.mainModel = path
                    if wasRunning { manager.startMain() }
                    message += " \(next.name) is now your main model."
                } else {
                    message += " You have no chat model now. Set one up below."
                }
            }
        } catch {
            message = "Couldn't move \(folder) to the Trash: \(error.localizedDescription)"
            if wasMain, wasRunning { manager.startMain() }
        }
        if model.job != .chat { manager.startJobs() }
    }

    /// Runs one tiny job the way other apps do, so "works" means it works for them too.
    @MainActor func test(_ model: CatalogModel) async {
        rescan()
        guard busy == nil, let folder = installed[model.repo] else { return }
        busy = model.repo
        message = "Testing \(model.name)… The first time can take a minute."
        defer { busy = nil }
        do {
            if model.job == .chat {
                guard manager.isServerAlive else { throw SetupError("it isn't running. Click Start All in the menu bar, then test again.") }
                guard await answerSpeed(manager.expand(manager.mainModel)) != nil else {
                    throw SetupError("it didn't answer. See the server log.")
                }
            } else {
                try await testJob(model.job, name: URL(fileURLWithPath: folder).lastPathComponent)
            }
            message = "\(model.name) works."
        } catch {
            message = "\(model.name) doesn't work right now: \(error.localizedDescription)"
        }
    }

    @MainActor private func testJob(_ job: Job, name: String) async throws {
        let log = "Details: \(manager.expand(manager.logsDir))/jobs.log"
        if !manager.isAlive("jobs") { manager.startJobs() }
        let deadline = Date().addingTimeInterval(20)
        while await !manager.checkHealth(port: "8084") {
            guard Date() < deadline, !manager.isQuitting else { throw SetupError("its helper didn't start. \(log)") }
            try await Task.sleep(for: .milliseconds(300))
        }
        let words = "This is a test."
        let path: String
        let body: Data
        var type = "application/json"
        switch job {
        case .chat: return
        case .images:
            path = "images/generations"
            body = try JSONSerialization.data(
                withJSONObject: ["model": name, "prompt": "a red circle", "size": "256x256", "steps": 1] as [String: Any])
        case .speak:
            path = "audio/speech"
            body = try JSONSerialization.data(withJSONObject: ["model": name, "input": words, "voice": "ryan"])
        case .transcribe:
            path = "audio/transcriptions"
            let boundary = UUID().uuidString
            type = "multipart/form-data; boundary=\(boundary)"
            body =
                Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\n\(name)\r\n--\(boundary)\r\n".utf8)
                + Data("Content-Disposition: form-data; name=\"file\"; filename=\"test.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8)
                + (try await Self.spoken(words)) + Data("\r\n--\(boundary)--\r\n".utf8)
        case .read:
            path = "chat/completions"
            let image = NSImage(size: NSSize(width: 480, height: 120), flipped: false) { frame in
                NSColor.white.setFill()
                frame.fill()
                (words as NSString).draw(
                    at: NSPoint(x: 24, y: 40), withAttributes: [.font: NSFont.systemFont(ofSize: 36), .foregroundColor: NSColor.black])
                return true
            }
            guard let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
            else { throw SetupError("the test page couldn't be drawn.") }
            let page = ["type": "image_url", "image_url": ["url": "data:image/png;base64," + png.base64EncodedString()]] as [String: Any]
            body = try JSONSerialization.data(
                withJSONObject: ["model": name, "messages": [["role": "user", "content": [page]]]] as [String: Any])
        }
        guard let url = URL(string: "http://127.0.0.1:8084/v1/\(path)") else { return }
        var request = URLRequest(url: url, timeoutInterval: 300)
        request.httpMethod = "POST"
        request.setValue(type, forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        guard let (data, response) = try? await URLSession.shared.data(for: request) else { throw SetupError("it didn't answer. \(log)") }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            let error = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? [String: Any]
            throw SetupError("\(error?["message"] as? String ?? "it reported a problem.") \(log)")
        }
        // Speech is sound and a picture is long; the other two must have found the word.
        let found =
            job == .speak || job == .images
            ? data.count > 5_000 : String(bytes: data, encoding: .utf8)?.localizedCaseInsensitiveContains("test") == true
        guard found else { throw SetupError("it answered, but with the wrong result. Try again. \(log)") }
    }

    /// The system voice, as the kind of sound file the transcriber takes.
    private static func spoken(_ words: String) async throws -> Data {
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: wav) }
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-o", wav.path, "--data-format=LEI16@16000", words]
        try say.run()
        await Task.detached { say.waitUntilExit() }.value
        guard say.terminationStatus == 0 else { throw SetupError("the test recording couldn't be made.") }
        return try Data(contentsOf: wav)
    }

    func clearMessage() {
        if busy == nil { message = "" }
    }

    func cancelDownload() {
        guard let download, download.isRunning else { return }
        cancelled = true
        download.terminate()
    }

    @MainActor private func fetch(_ model: CatalogModel) async throws -> String {
        let files = FileManager.default
        let hf = URL(fileURLWithPath: manager.expand(manager.pythonPath)).deletingLastPathComponent().appendingPathComponent("hf")
        guard files.isExecutableFile(atPath: hf.path) else {
            throw SetupError("The downloader is missing at \(hf.path). Check the Python path in Settings → Runtime.")
        }
        let final = modelsDir.appendingPathComponent(model.folder)
        guard !files.fileExists(atPath: final.path) else {
            throw SetupError("\(final.path) already exists but doesn't hold this model. Rename or remove it, then try again.")
        }
        let partial = modelsDir.appendingPathComponent(model.folder + ".partial")
        try files.createDirectory(at: partial, withIntermediateDirectories: true)
        try requireSpace(model.bytes - Self.diskUse(partial), for: model)
        message = "Downloading \(model.name)…"
        try await run(
            hf, ["download", model.repo, "--revision", model.revision, "--local-dir", partial.path],
            environment: ["HF_HUB_DISABLE_PROGRESS_BARS": "1", "HF_HUB_DISABLE_TELEMETRY": "1"],
            log: "download", filling: [partial], total: model.bytes)
        guard Self.holds(partial, model) else {
            throw SetupError("The download is incomplete. Set up again to continue it.")
        }
        try files.moveItem(at: partial, to: final)
        return final.path
    }

    @MainActor private func installEngine(for model: CatalogModel) async throws {
        // A Python chosen in the settings is the user's own.
        guard manager.pythonPath == Engine.defaultPython else { return }
        switch Engine.state {
        case .ready: return
        case .foreign: throw SetupError("\(Engine.folder.path) is damaged. Move it to the Trash, then click Set Up again.")
        case .missing: break
        }
        let files = FileManager.default
        guard files.isExecutableFile(atPath: Engine.uv.path), let packages = try? String(contentsOf: Engine.requirements, encoding: .utf8)
        else {
            throw SetupError("This copy of Local AI is incomplete. Download it again from GitHub.")
        }
        try files.createDirectory(at: modelsDir, withIntermediateDirectories: true)
        let partial = Self.diskUse(modelsDir.appendingPathComponent(model.folder + ".partial"))
        try requireSpace(Engine.neededBytes + (installed[model.repo] == nil ? model.bytes - partial : 0), for: model)

        message = "Getting things ready. This only happens the first time…"
        try "".write(to: Engine.stamp, atomically: true, encoding: .utf8)
        // Everything stays in ~/local-ai, and settings from another uv on this Mac are ignored.
        let environment = ["UV_NO_CONFIG": "1", "UV_CACHE_DIR": Engine.cache.path, "UV_PYTHON_INSTALL_DIR": Engine.pythons.path]
        for arguments in [
            ["venv", Engine.folder.path, "--python", "3.12", "--managed-python", "--clear"],
            [
                "pip", "install", "--python", Engine.python.path, "--require-hashes", "--only-binary", ":all:",
                "--compile-bytecode", "-r", Engine.requirements.path,
            ],
        ] {
            try await run(
                Engine.uv, arguments, environment: environment, log: "engine",
                filling: [Engine.cache, Engine.pythons], total: Engine.downloadBytes)
        }
        try packages.write(to: Engine.stamp, atomically: true, encoding: .utf8)
        try? files.removeItem(at: Engine.cache)  // only needed to continue an interrupted install
    }

    private func requireSpace(_ bytes: Int64, for model: CatalogModel) throws {
        let free =
            try modelsDir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
            ?? 0
        let wanted = bytes + 5_000_000_000  // macOS needs some room too
        guard free > wanted else {
            throw SetupError("Not enough disk space: \(model.name) needs \(wanted.sizeText) free and you have \(free.sizeText).")
        }
    }

    /// Runs a download to the end, showing how full its folders are.
    @MainActor private func run(
        _ tool: URL, _ arguments: [String], environment: [String: String], log name: String,
        filling folders: [URL], total: Int64
    ) async throws {
        guard !cancelled else { throw CancellationError() }
        let logs = URL(fileURLWithPath: manager.expand(manager.logsDir))
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let logFile = logs.appendingPathComponent(name + ".log")
        try Data().write(to: logFile)
        let log = try FileHandle(forWritingTo: logFile)
        defer { try? log.close() }

        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        process.standardOutput = log
        process.standardError = log
        try process.run()
        download = process
        while process.isRunning {
            let used = await Task.detached { folders.map(Self.diskUse).reduce(0, +) }.value
            progress = min(0.99, Double(used) / Double(total))
            try? await Task.sleep(for: .seconds(1))
        }
        progress = nil
        guard process.terminationStatus == 0 else {
            throw SetupError("The download failed. Check your internet connection and try again. Details: \(logFile.path)")
        }
    }

    private static func diskUse(_ folder: URL) -> Int64 {
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) else {
            return 0
        }
        var total: Int64 = 0
        for case let file as URL in walker {
            total += Int64((try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
        }
        return total
    }

    @MainActor private func use(_ folder: String, _ model: CatalogModel) async throws {
        let previous = manager.mainModel
        restart(with: folder)
        message = "Starting \(model.name)…"
        if let speed = await answerSpeed(folder) {
            message = "\(model.name) works" + (speed > 0 ? ", at about \(Int(speed.rounded())) tokens per second." : ".")
            return
        }
        guard !manager.isQuitting else { return }
        guard manager.expand(previous) != folder, FileManager.default.fileExists(atPath: manager.expand(previous)) else {
            throw SetupError("\(model.name) didn't answer. See the server log.")
        }
        restart(with: previous)
        throw SetupError("\(model.name) didn't answer, so your previous model is back. See the server log.")
    }

    @MainActor private func restart(with path: String) {
        stopMain()
        manager.mainModel = path
        manager.startMain()
    }

    @MainActor private func stopMain() {
        manager.stopServer(name: "server", sync: true)
        manager.mainStatus = .offline
    }

    /// Asks for a short answer until the model has loaded, and returns its speed, or 0 if the server doesn't report one.
    /// Nil if the model can't load, the server stops, or it takes over five minutes.
    @MainActor private func answerSpeed(_ path: String) async -> Double? {
        guard let url = URL(string: "http://127.0.0.1:\(manager.mainPort.trimmingCharacters(in: .whitespaces))/v1/chat/completions") else {
            return nil
        }
        var request = URLRequest(url: url, timeoutInterval: 120)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(
            withJSONObject: [
                "model": path, "max_tokens": 64, "messages": [["role": "user", "content": "Write two sentences about the sea."]],
            ] as [String: Any])
        let deadline = Date().addingTimeInterval(300)
        while Date() < deadline, manager.isServerAlive, !manager.isQuitting {
            if let (data, response) = try? await URLSession.shared.data(for: request) {
                if (response as? HTTPURLResponse)?.statusCode == 200 {
                    let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                    return (reply?["timings"] as? [String: Any])?["predicted_per_second"] as? Double ?? 0
                }
                // Any other error is final: the server stays up after a model fails to load.
                guard String(bytes: data, encoding: .utf8)?.contains("model_loading") == true else { return nil }
            }
            try? await Task.sleep(for: .seconds(1))
        }
        return nil
    }
}

struct SetupError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

extension Int64 {
    fileprivate var sizeText: String { formatted(.byteCount(style: .file)) }
}

struct ModelPickerPane: View {
    @ObservedObject var manager: ServerManager
    @ObservedObject private var setup = ModelSetup.shared
    @AppStorage("lai_ui_theme") private var theme = Theme.glass
    @State private var showTooBig = false
    @State private var removing: CatalogModel?
    @AppStorage("lai_ui_job") private var job = Job.chat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let hardware = Hardware.current

    var body: some View {
        let models = CatalogModel.all.filter { $0.job == job }
        let best = hardware.recommended(for: job)
        let others = models.filter { hardware.fit($0) != .tooBig && $0.id != best?.id }
        let tooBig = models.filter { hardware.fit($0) == .tooBig }
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(hardware.chip)
                        .font(.system(size: 34, weight: .semibold, design: .rounded))
                    Text("\(hardware.memory.formatted(.byteCount(style: .memory))) memory")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 6)

                JobTabs(selection: $job)

                if let best { hero(best) }

                if !setup.message.isEmpty {
                    Text(setup.message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .padding(.horizontal, 6)
                }

                if !others.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(others) { model in
                            row(model)
                            if model.id != others.last?.id { Divider().opacity(0.5).padding(.horizontal, 18) }
                        }
                    }
                    .padding(.vertical, 6)
                    .glassCard()
                }

                if !tooBig.isEmpty { tooBigList(tooBig) }

                Text(job.footer)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
            }
            .padding(24)
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.never)
        .scrollEdgeEffectStyle(.soft, for: .top)
        .animation(reduceMotion ? nil : .smooth, value: setup.busy)
        .onChange(of: job) { setup.clearMessage() }
        .confirmationDialog(
            "Remove \(removing?.name ?? "this model")?",
            isPresented: .init {
                removing != nil
            } set: {
                if !$0 { removing = nil }
            },
            presenting: removing
        ) { model in
            Button("Move to Trash", role: .destructive) { setup.remove(model) }
        } message: { model in
            let inUse = setup.removable(model).map(setup.isMain) ?? false
            Text(
                (inUse
                    ? "This is the model you're using. It will be stopped first, and other apps that use it, such as OpenCode, will stop working.\n\n"
                    : "")
                    + "Using it again means downloading \(model.bytes.sizeText), unless you put it back from the Trash.")
        }
        .onAppear {
            #if DEBUG
                _ = CatalogModel.selfCheck
                _ = Engine.selfCheck
            #endif
            setup.rescan()
        }
    }

    private func hero(_ model: CatalogModel) -> some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Best for this Mac")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(model.name)
                    .font(.system(size: 24, weight: .semibold, design: .rounded))
                Text(detail(model))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            action(model, prominent: true)
        }
        .padding(22)
        .glassCard(.regular.tint(theme.accent.opacity(0.16)), radius: 28)
    }

    private func row(_ model: CatalogModel) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(model.name).font(.body.weight(.medium))
                    // Fitting is the normal case in this list, so only the exception is marked.
                    if hardware.fit(model) == .tight {
                        Text("Tight fit").font(.caption).foregroundStyle(.orange)
                    }
                }
                Text(detail(model)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            action(model, prominent: false)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 11)
    }

    private func tooBigList(_ models: [CatalogModel]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(reduceMotion ? nil : .snappy) { showTooBig.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Text("\(models.count) too big for this Mac")
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .rotationEffect(.degrees(showTooBig ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(showTooBig ? "Expanded" : "Collapsed")
            if showTooBig {
                ForEach(models) { model in
                    HStack {
                        Text(model.name)
                        Spacer()
                        Text("needs about \((Double(Hardware.needed(model)) / 1e9).formatted(.number.precision(.fractionLength(0)))) GB")
                    }
                }
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 6)
    }

    private func detail(_ model: CatalogModel) -> String {
        model.note + " · "
            + (setup.installed[model.repo] != nil
                ? "On this Mac"
                : model.bytes.sizeText + (setup.unfinished[model.repo] != nil ? ", partly downloaded" : ""))
    }

    @ViewBuilder private func action(_ model: CatalogModel, prominent: Bool) -> some View {
        let folder = setup.installed[model.repo]
        if setup.busy == model.repo {
            if let progress = setup.progress {
                ProgressView(value: progress).frame(width: 90)
                Text(progress, format: .percent.precision(.fractionLength(0)))
                    .font(.callout.monospacedDigit())
                    .contentTransition(.numericText())
                Button("Stop") { setup.cancelDownload() }.buttonStyle(.glass).buttonBorderShape(.capsule)
            } else {
                ProgressView().controlSize(.small)
            }
        } else {
            if let folder {
                CopyButton(title: "Copy folder path for other apps", text: { folder })
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Copy the model's folder path for other apps")
            }
            if setup.removable(model) != nil {
                Button("Remove \(model.name)…", systemImage: "trash") { removing = model }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .disabled(setup.busy != nil)
                    .help("Move this model to the Trash")
            }
            if let folder, model.job != .chat || setup.isMain(folder) {
                Label(model.job == .chat ? "In use" : "Ready", systemImage: "checkmark").foregroundStyle(.secondary)
                Button("Test") { Task { await setup.test(model) } }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                    .disabled(setup.busy != nil)
                    .help("Check that \(model.name) works")
            } else {
                let button = Button(folder == nil ? "Set Up" : "Use") { Task { await setup.setUp(model) } }
                    .buttonBorderShape(.capsule)
                    .disabled(setup.busy != nil)
                if prominent {
                    button.buttonStyle(.glassProminent).controlSize(.large)
                } else {
                    button.buttonStyle(.glass).tint(nil)  // only the recommended one gets the theme colour
                }
            }
        }
    }
}
