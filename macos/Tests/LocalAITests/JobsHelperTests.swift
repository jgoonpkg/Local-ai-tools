import XCTest

@testable import LocalAI

/// Uses a stand-in for Python that only records how it was started.
final class JobsHelperTests: XCTestCase {
    private var folder = URL(fileURLWithPath: "/")
    private var manager: ServerManager?
    private let defaults = UserDefaults.standard
    private let keys = ["lai_python", "lai_logs_dir", "lai_auto_start"]

    override func setUpWithError() throws {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: Engine.script("jobs_server.py")), "needs the repository in ~/local-ai")
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let python = folder.appendingPathComponent("python")
        try "#!/bin/sh\necho \"$@\" >> '\(folder.path)/starts'\nexec sleep 60\n".write(to: python, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: python.path)
        setenv("LOCAL_AI_CONFIG", folder.appendingPathComponent("stack.json").path, 1)
        defaults.set(python.path, forKey: "lai_python")
        defaults.set(folder.appendingPathComponent("logs").path, forKey: "lai_logs_dir")
        defaults.set(false, forKey: "lai_auto_start")
    }

    override func tearDown() {
        manager?.stopServer(name: "jobs", sync: true)
        manager = nil
        keys.forEach(defaults.removeObject)
        unsetenv("LOCAL_AI_CONFIG")
        try? FileManager.default.removeItem(at: folder)
    }

    private func open() -> ServerManager {
        let manager = ServerManager()
        manager.jobsPort = "1"  // nothing answers there, so a Local AI in use on this Mac is left alone
        manager.findJobs = { [.images: "/models/flux", .read: "/models/ocr"] }
        self.manager = manager
        return manager
    }

    private func starts() -> [String] {
        let text = (try? String(contentsOf: folder.appendingPathComponent("starts"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").map { String($0.drop { $0 != " " }.dropFirst()) }
    }

    private func wait(for count: Int) {
        let deadline = Date().addingTimeInterval(5)
        while starts().count < count, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }

    func testOpeningTheAppStartsTheHelperWithoutAutoStart() {
        let manager = open()
        wait(for: 1)
        XCTAssertEqual(starts(), ["1 images=/models/flux read=/models/ocr"])
        XCTAssertNotEqual(manager.mainStatus, .loading, "the main model still waits for Start")
    }

    func testRowsStartAndStopOneModel() {
        let manager = open()
        wait(for: 1)
        manager.stopJob(.read)
        XCTAssertEqual(manager.jobStatus, [.images: .starting, .read: .stopped])
        manager.startJob(.read)
        XCTAssertEqual(starts().count, 1, "the running helper is kept, with any work it is doing")

        manager.stopStack()
        XCTAssertEqual(manager.jobStatus, [:])
        manager.startJob(.read)  // at once, while the old helper may still be closing
        wait(for: 2)
        XCTAssertEqual(starts().last, "1 images=/models/flux read=/models/ocr off=images")
        XCTAssertEqual(manager.jobStatus[.images], .stopped)
    }
}
