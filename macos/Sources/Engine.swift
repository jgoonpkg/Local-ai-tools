import Foundation

/// Python and the packages that run the models. The app installs them the first time a model is set up.
enum Engine {
    static let defaultPython = "~/local-ai/.venv/bin/python"
    /// Roughly what the finished download takes on disk, for the progress bar, and what the whole install needs.
    static let downloadBytes: Int64 = 900_000_000
    static let neededBytes: Int64 = 2_000_000_000

    static var folder: URL { home.appendingPathComponent(".venv") }
    static var python: URL { folder.appendingPathComponent("bin/python") }
    static var cache: URL { home.appendingPathComponent(".engine-cache") }
    static var pythons: URL { home.appendingPathComponent("python") }
    static var uv: URL { bundled("uv") }
    static var requirements: URL { bundled("engine-requirements.txt") }
    /// Exists only for an engine this app installed: empty while installing, then a copy of its package list.
    static var stamp: URL { home.appendingPathComponent(".engine") }

    private static var home: URL { URL(fileURLWithPath: ("~/local-ai" as NSString).expandingTildeInPath) }
    private static func bundled(_ name: String) -> URL {
        (Bundle.main.resourceURL ?? Bundle.main.bundleURL).appendingPathComponent("engine/\(name)")
    }

    enum State { case ready, missing, foreign }

    /// `foreign` is a broken environment that this app didn't make, so it must not be changed.
    static var state: State {
        state(
            stamp: try? String(contentsOf: stamp, encoding: .utf8), wanted: try? String(contentsOf: requirements, encoding: .utf8),
            works: ["python", "hf"].allSatisfy {
                FileManager.default.isExecutableFile(atPath: folder.appendingPathComponent("bin/\($0)").path)
            },
            exists: (try? FileManager.default.attributesOfItem(atPath: folder.path)) != nil)
    }

    static func state(stamp: String?, wanted: String?, works: Bool, exists: Bool) -> State {
        guard let stamp else { return works ? .ready : exists ? .foreign : .missing }
        return works && !stamp.isEmpty && (wanted == nil || stamp == wanted) ? .ready : .missing
    }

    /// The app's own copy, so it always matches the app. A build run outside an app bundle uses the repository.
    static func script(_ name: String) -> String {
        let own = bundled(name).path
        return FileManager.default.fileExists(atPath: own) ? own : home.appendingPathComponent("app/\(name)").path
    }

    #if DEBUG
        static let selfCheck: Void = {
            assert(state(stamp: nil, wanted: "a", works: true, exists: true) == .ready)  // installed by hand
            assert(state(stamp: nil, wanted: "a", works: false, exists: true) == .foreign)
            assert(state(stamp: nil, wanted: "a", works: false, exists: false) == .missing)
            assert(state(stamp: "", wanted: "a", works: true, exists: true) == .missing)  // interrupted
            assert(state(stamp: "a", wanted: "a", works: true, exists: true) == .ready)
            assert(state(stamp: "a", wanted: "b", works: true, exists: true) == .missing)  // newer app
            assert(state(stamp: "a", wanted: "a", works: false, exists: true) == .missing)
        }()
    #endif
}
