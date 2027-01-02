import XCTest

@testable import LocalAI

/// Uses a stand-in for Python, and ports where nothing answers, so a Local AI in use on this Mac is left alone.
final class ServerLifecycleTests: XCTestCase {
    private var folder = URL(fileURLWithPath: "/")
    private var manager: ServerManager?
    private var savedDefaults: [String: Any] = [:]
    private let defaults = UserDefaults.standard

    override func setUpWithError() throws {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: Engine.script("mlx_server.py")), "needs the repository in ~/local-ai")
        savedDefaults = defaults.dictionaryRepresentation().filter { $0.key.hasPrefix("lai_") }
        savedDefaults.keys.forEach(defaults.removeObject)
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("model"), withIntermediateDirectories: true)
        setenv("LOCAL_AI_CONFIG", folder.appendingPathComponent("stack.json").path, 1)
        defaults.set(folder.appendingPathComponent("python").path, forKey: "lai_python")
        defaults.set(folder.appendingPathComponent("logs").path, forKey: "lai_logs_dir")
        defaults.set(folder.appendingPathComponent("model").path, forKey: "lai_main_model")
        for (key, port) in [("main", "2"), ("router", "3"), ("embed", "4")] { defaults.set(port, forKey: "lai_\(key)_port") }
        defaults.set(false, forKey: "lai_router_on")
        defaults.set(false, forKey: "lai_embed_on")
    }

    override func tearDown() {
        manager?.stopStack(wait: true)
        manager = nil
        defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("lai_") }.forEach(defaults.removeObject)
        savedDefaults.forEach { defaults.set($1, forKey: $0) }
        unsetenv("LOCAL_AI_CONFIG")
        try? FileManager.default.removeItem(at: folder)
    }

    private func open(python script: String = "exec sleep 60") throws -> ServerManager {
        let python = folder.appendingPathComponent("python")
        try "#!/bin/sh\necho \"$@\" >> '\(folder.path)/starts'\n\(script)\n".write(to: python, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: python.path)
        let manager = ServerManager()
        manager.jobsPort = "1"
        manager.findJobs = { [:] }
        self.manager = manager
        return manager
    }

    private func wait(until done: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !done(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }

    private var starts: String { (try? String(contentsOf: folder.appendingPathComponent("starts"), encoding: .utf8)) ?? "" }

    private func savedConfig() throws -> [String: Any] {
        let data = try Data(contentsOf: folder.appendingPathComponent("stack.json"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testHealthTellsAFailedOrLoadingModelFromAReadyOne() {
        let cases: [(String, ServerStatus)] = [
            (#"{"preload_failures": {"text_generation": {}}, "loaded_models": {}}"#, .failed),
            (#"{"preload_failures": {"text_generation": {}}, "loaded_models": {"text_generation": {}}}"#, .online),
            (#"{"preload_in_progress": true}"#, .loading),
            (#"{"model_ready": false, "preload_failures": {}, "loaded_models": {"embedding": {}}}"#, .online),
            ("ok", .online),
        ]
        for (body, expected) in cases { XCTAssertEqual(ServerStatus.health(Data(body.utf8)), expected, body) }
    }

    func testACrashIsReportedAndAStopIsNot() throws {
        let manager = try open(python: "exit 1")
        manager.startMain()
        wait { manager.statusMessage.contains("unexpectedly") }
        XCTAssertTrue(manager.statusMessage.contains("stopped unexpectedly"), manager.statusMessage)

        let steady = try open()
        steady.startMain()
        wait { !steady.isServerAlive ? false : self.starts.split(separator: "\n").count == 2 }
        steady.stopMain()
        wait { !steady.isServerAlive }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertFalse(steady.statusMessage.contains("unexpectedly"), steady.statusMessage)
    }

    func testTwoServersOnOnePortAreRefused() throws {
        let manager = try open()
        for port in ["3", "1"] {
            manager.routerEnabled = true
            manager.mainPort = port
            manager.startMain()
            XCTAssertTrue(manager.statusMessage.contains("port \(port) is also used by"), manager.statusMessage)
        }
        XCTAssertEqual(starts, "")
    }

    func testANewModelSkipsTheHelpersPort() throws {
        let manager = try open()
        manager.jobsPort = "8084"
        manager.addExtra()
        manager.addExtra()
        XCTAssertEqual(manager.extras.map(\.port), ["8083", "8085"])
    }

    func testAnUnusableContextSizeStartsWithTheSavedOne() throws {
        for text in ["", "abc", "-5"] {
            let manager = try open()
            manager.mainKVSize = text
            XCTAssertEqual(try savedConfig()["ctx"] as? Int, 24576)
            manager.startMain()
            wait { self.starts.contains("\n") }
            XCTAssertTrue(starts.contains("--max-kv-size 24576 "), starts)
            manager.stopStack(wait: true)
            try FileManager.default.removeItem(at: folder.appendingPathComponent("starts"))
        }
    }

    func testFullContextUsesTheModelsLimitAndTheChosenChunk() throws {
        try #"{"text_config": {"max_position_embeddings": 262144}}"#.write(
            to: folder.appendingPathComponent("model/config.json"), atomically: true, encoding: .utf8)
        let manager = try open(python: "env >> '\(folder.path)/env'; exec sleep 60")
        manager.fullContext = true
        manager.readChunkSize = "4096"
        XCTAssertEqual(try savedConfig()["full_context"] as? Bool, true)
        XCTAssertEqual(try savedConfig()["read_chunk"] as? String, "4096")
        XCTAssertEqual(try savedConfig()["ctx"] as? Int, 24576, "the chosen size is kept for when it is turned off")
        manager.startMain()
        let started = { (try? String(contentsOf: self.folder.appendingPathComponent("env"), encoding: .utf8)) ?? "" }
        wait { started().contains("MLX_VLM_TOKEN_QUEUE_TIMEOUT=") }
        XCTAssertTrue(starts.contains("--max-kv-size 262144 "), starts)
        XCTAssertTrue(starts.contains("--prefill-step-size 4096"), starts)
        XCTAssertFalse(started().contains("APC_ENABLED=1"))
        XCTAssertEqual(ServerManager().readChunkSize, "4096")
        manager.readChunkSize = "lots"
        XCTAssertEqual(try savedConfig()["read_chunk"] as? String, "auto")
    }

    func testAutomaticChunkFitsTheMemory() {
        let sizes = [8, 16, 24, 32, 64].map { readChunk("", memory: UInt64($0) << 30) }
        XCTAssertEqual(sizes, [256, 512, 1024, 1024, 2048])
        XCTAssertEqual(readChunk("3000", memory: 8 << 30), 3000)
    }

    func testExtraFlagsReachStackJSON() throws {
        try #"{"version": 1, "main": {"port": 2}}"#.write(
            to: folder.appendingPathComponent("stack.json"), atomically: true, encoding: .utf8)
        defaults.set("--draft-model /m", forKey: "lai_main_flags")
        let manager = try open()
        XCTAssertEqual((try savedConfig()["main"] as? [String: Any])?["extra_flags"] as? String, "--draft-model /m")
        manager.mainExtraFlags = ""
        XCTAssertEqual((try savedConfig()["main"] as? [String: Any])?["extra_flags"] as? String, "")
    }

    func testAPresetRemembersFullContext() throws {
        let manager = try open()
        manager.fullContext = true
        manager.readChunkSize = "300"
        manager.savePreset(named: "long")
        manager.fullContext = false
        manager.readChunkSize = ""
        manager.applySaved(manager.presets[0])
        XCTAssertTrue(manager.fullContext)
        XCTAssertEqual(manager.readChunkSize, "300")
        manager.presets[0].profile.fullContext = nil  // saved by an older version
        manager.presets[0].profile.readChunkSize = nil
        manager.applySaved(manager.presets[0])
        XCTAssertFalse(manager.fullContext)
        XCTAssertEqual(manager.readChunkSize, "")
    }

    func testAPresetDoesNotHideAMissingModel() throws {
        let manager = try open()
        manager.savePreset(named: "old")
        manager.startMain()
        manager.presets[0].profile.mainModel = "/no/such/model"
        manager.applySaved(manager.presets[0])
        XCTAssertTrue(manager.statusMessage.contains("main model is missing"), manager.statusMessage)
    }
}
