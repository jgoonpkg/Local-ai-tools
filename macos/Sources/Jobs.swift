import AVFoundation
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

/// What a model is for. Everything except chat runs only while it is being used.
enum Job: String, CaseIterable, Identifiable {
    case chat, images, transcribe, speak, read

    var id: String { rawValue }

    var title: String {
        switch self {
        case .chat: return "Chat & Code"
        case .images: return "Images"
        case .transcribe: return "Transcribe"
        case .speak: return "Speak"
        case .read: return "Read"
        }
    }

    var icon: String {
        switch self {
        case .chat: return "text.bubble"
        case .images: return "photo"
        case .transcribe: return "waveform"
        case .speak: return "speaker.wave.2"
        case .read: return "doc.text.viewfinder"
        }
    }

    var footer: String {
        switch self {
        case .chat:
            return "Set Up downloads a model, makes it your main model and checks that it answers. Your other models stay on disk. "
                + "Apps that ask for a model by its folder, such as OpenCode, need the new path in their settings."
        case .images, .transcribe, .speak, .read:
            return "Runs on this Mac and leaves your main model alone. It uses memory only while it works."
        }
    }
}

enum JobOutput {
    case text(String), image(Data), audio(Data)
}

/// Runs one job at a time on its own short-lived server, so its memory is free again straight after.
@MainActor final class JobRunner: ObservableObject {
    static let shared = JobRunner()
    static let voices = ["Ryan", "Aiden", "Serena", "Vivian"]
    static let shapes = ["Square": "1024x1024", "Wide": "1152x768", "Tall": "768x1152"]

    @Published private(set) var running: Job?
    @Published private(set) var status = ""
    @Published private(set) var errors: [Job: String] = [:]
    @Published private(set) var outputs: [Job: JobOutput] = [:]

    private let manager = ServerManager.shared
    private var stopped = false
    private var base = ""

    func clear(_ job: Job) {
        outputs[job] = nil
    }

    func stop() {
        stopped = true
        manager.stopServer(name: "tools")
    }

    func createImage(_ prompt: String, shape: String, model: String) async {
        await run(.images, "Drawing…") {
            let data = try await self.post("images/generations", json: [
                "model": model, "prompt": prompt, "size": Self.shapes[shape] ?? "1024x1024", "steps": 4, "response_format": "b64_json"
            ])
            let reply = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            guard let encoded = (reply?["data"] as? [[String: Any]])?.first?["b64_json"] as? String,
                  let image = Data(base64Encoded: encoded) else { throw SetupError("The model returned no picture. Try again.") }
            return .image(image)
        }
    }

    func speak(_ text: String, voice: String, model: String) async {
        await run(.speak, "Speaking…") {
            let parts = Self.speechParts(text)
            var sound = Data()
            for (index, part) in parts.enumerated() {
                if parts.count > 1 { self.status = "Speaking part \(index + 1) of \(parts.count)…" }
                // The model's own settings: with the server's defaults it drifts into long silences.
                let request: [String: Any] = [
                    "model": model, "input": part, "voice": voice.lowercased(), "response_format": "wav", "max_tokens": 600,
                    "temperature": 0.9, "top_p": 1.0, "top_k": 50, "repetition_penalty": 1.05
                ]
                var data = try await self.post("audio/speech", json: request)
                // 600 tokens is 48 seconds, far more than a part needs, so reaching it means the model got stuck.
                if data.count > 47 * 48_000 { data = try await self.post("audio/speech", json: request) }
                guard data.count > 44, data[36..<40] == Data("data".utf8) else { throw SetupError("The model returned no sound. Try again.") }
                if sound.isEmpty { sound = data.prefix(44) }
                sound += data.dropFirst(44)
            }
            guard !sound.isEmpty else { throw SetupError("There is nothing to say.") }
            // The header holds two sizes: everything after byte 8, and the sound itself.
            for (offset, size) in [(4, sound.count - 8), (40, sound.count - 44)] {
                withUnsafeBytes(of: UInt32(size).littleEndian) { sound.replaceSubrange(offset..<offset + 4, with: $0) }
            }
            return .audio(sound)
        }
    }

    func transcribe(_ file: URL, model: String) async {
        await run(.transcribe, "Listening…") {
            let wav = try await Self.convertToWav(file)
            let boundary = UUID().uuidString
            var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\n\(model)\r\n".utf8)
            body += Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n".utf8)
            body += Data("Content-Type: audio/wav\r\n\r\n".utf8) + wav + Data("\r\n--\(boundary)--\r\n".utf8)
            let data = try await self.post("audio/transcriptions", body: body, type: "multipart/form-data; boundary=\(boundary)")
            let reply = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let text = (reply?["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw SetupError("No speech was found in \(file.lastPathComponent).") }
            return .text(text)
        }
    }

    func read(_ file: URL, model: String) async {
        await run(.read, "Reading…") {
            let document = PDFDocument(url: file)
            let count = document?.pageCount ?? 1
            guard document?.isLocked != true, count > 0 else {
                throw SetupError("\(file.lastPathComponent) is locked or empty. Unlock it in Preview, then try again.")
            }
            var pages: [String] = []
            for index in 0..<count {
                if count > 1 { self.status = "Reading page \(index + 1) of \(count)…" }
                let image = document.map { $0.page(at: index)?.thumbnail(of: CGSize(width: 1700, height: 1700), for: .cropBox) }
                    ?? NSImage(contentsOf: file)
                guard let png = image.flatMap(Self.png) else { throw SetupError("Can't open \(file.lastPathComponent) as a picture or PDF.") }
                pages.append(try await self.readPage(png, model: model))
            }
            let text = pages.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw SetupError("No text was found in \(file.lastPathComponent).") }
            return .text(text)
        }
    }

    private func readPage(_ png: Data, model: String) async throws -> String {
        let content: [[String: Any]] = [
            ["type": "image_url", "image_url": ["url": "data:image/png;base64," + png.base64EncodedString()]],
            ["type": "text", "text": "Text Recognition:"]
        ]
        let data = try await post("chat/completions", json: [
            "model": model, "max_tokens": 6000, "temperature": 0, "messages": [["role": "user", "content": content]]
        ])
        let reply = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let choice = (reply?["choices"] as? [[String: Any]])?.first,
              let text = (choice["message"] as? [String: Any])?["content"] as? String
        else { throw SetupError("The model returned no text. Try again.") }
        let page = Self.unfenced(text)
        return choice["finish_reason"] as? String == "length" ? page + "\n[This page was cut off here.]" : page
    }

    /// The voice model goes silent after 96 seconds, so it gets a few sentences at a time.
    static func speechParts(_ text: String, limit: Int = 240) -> [String] {
        var pieces: [String] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { sentence, _, _, _ in
            guard let sentence else { return }
            pieces += sentence.count <= limit ? [sentence] : sentence.split(whereSeparator: \.isWhitespace).map { $0 + " " }
        }
        var parts: [String] = []
        for piece in pieces {
            if let last = parts.last, last.count + piece.count <= limit { parts[parts.count - 1] = last + piece } else { parts.append(piece) }
        }
        return parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// The model sometimes wraps a page in a Markdown code fence, even an empty one.
    static func unfenced(_ text: String) -> String {
        var lines = text.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
        guard lines.count > 1, lines.first?.hasPrefix("```") == true, lines.last == "```" else { return text }
        lines.removeFirst()
        lines.removeLast()
        return lines.joined(separator: "\n")
    }

    #if DEBUG
    static let selfCheck: Void = {
        assert(unfenced("```markdown\n\n```").isEmpty)
        assert(unfenced("```\na\nb\n```") == "a\nb")
        let long = (1...40).map { "Sentence \($0) is here." }.joined(separator: " ") + String(repeating: " word", count: 200)
        assert(speechParts(long).allSatisfy { $0.count <= 240 })
        assert(speechParts(long).joined(separator: " ") == long)
        assert(speechParts("Hi there.") == ["Hi there."])
        assert(unfenced("a ```code``` b") == "a ```code``` b")
        assert(Job.allCases.allSatisfy { job in CatalogModel.all.contains { $0.job == job } })
    }()
    #endif

    private func run(_ job: Job, _ label: String, work: @escaping () async throws -> JobOutput) async {
        guard running == nil, !manager.isQuitting else { return }
        running = job
        stopped = false
        errors[job] = nil
        outputs[job] = nil  // an old result must not look like the new one
        status = "Getting ready…"
        defer { running = nil; manager.stopServer(name: "tools") }
        do {
            try await startServer()
            status = label
            outputs[job] = try await work()
        } catch {
            errors[job] = stopped ? "Stopped." : error.localizedDescription
        }
    }

    private func startServer() async throws {
        manager.stopServer(name: "tools", sync: true)  // one left behind by a crash
        guard let port = Self.freePort() else { throw SetupError("No free network port. Restart your Mac and try again.") }
        guard manager.startTools(port: port) else { throw SetupError(manager.statusMessage) }
        base = "http://127.0.0.1:\(port)"
        let deadline = Date().addingTimeInterval(90)
        while Date() < deadline, manager.isAlive("tools") {
            if await manager.checkHealth(port: String(port)) { return }
            try await Task.sleep(for: .milliseconds(300))
        }
        throw SetupError("The model server didn't start. Details: \(manager.expand(manager.logsDir))/tools.log")
    }

    private func post(_ path: String, json: [String: Any]) async throws -> Data {
        try await post(path, body: JSONSerialization.data(withJSONObject: json), type: "application/json")
    }

    private func post(_ path: String, body: Data, type: String) async throws -> Data {
        guard let url = URL(string: "\(base)/v1/\(path)") else { throw SetupError("Bad address: \(base)") }
        var request = URLRequest(url: url, timeoutInterval: 1800)
        request.httpMethod = "POST"
        request.setValue(type, forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let log = "\(manager.expand(manager.logsDir))/tools.log"
        guard let (data, response) = try? await URLSession.shared.data(for: request) else {
            throw SetupError("The model stopped before it finished. It may have run out of memory. Details: \(log)")
        }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            let detail = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["detail"] as? String
            throw SetupError("The model reported a problem: \(detail?.prefix(200) ?? "unknown"). Details: \(log)")
        }
        return data
    }

    /// Lets the system choose, so the job never talks to somebody else's server.
    static func freePort() -> UInt16? {
        let socket = socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { return nil }
        defer { close(socket) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        return withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socket, $0, length) == 0 && getsockname(socket, $0, &length) == 0
            }
        } ? UInt16(bigEndian: address.sin_port) : nil
    }

    /// The server reads few formats by itself; macOS converts the rest.
    private nonisolated static func convertToWav(_ file: URL) async throws -> Data {
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: wav) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
        process.arguments = ["-f", "WAVE", "-d", "LEI16@16000", "-c", "1", file.path, wav.path]
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw SetupError("Can't open \(file.lastPathComponent) as a sound file.") }
        return try Data(contentsOf: wav)
    }

    private static func png(_ image: NSImage) -> Data? {
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let scale = min(1, 1700 / CGFloat(max(source.width, source.height)))  // big photos only cost time
        let width = max(1, Int(CGFloat(source.width) * scale)), height = max(1, Int(CGFloat(source.height) * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        let frame = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(.white)
        context.fill(frame)
        context.interpolationQuality = .high
        context.draw(source, in: frame)
        return context.makeImage().flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) }
    }
}

/// The row of glass tabs at the top of the Models page.
struct JobTabs: View {
    @Binding var selection: Job
    @Namespace private var space
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Job.allCases) { job in
                let selected = job == selection
                Button { withAnimation(reduceMotion ? nil : .smooth(duration: 0.3)) { selection = job } } label: {
                    VStack(spacing: 5) {
                        Image(systemName: job.icon).font(.system(size: 17, weight: .medium)).frame(height: 20)
                        Text(job.title).font(.caption.weight(.medium)).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                    .background {
                        if selected {
                            RoundedRectangle(cornerRadius: 18).fill(.primary.opacity(0.1)).matchedGeometryEffect(id: "tab", in: space)
                        }
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(selected ? .primary : .secondary)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(5)
        .glassCard(radius: 23)
    }
}

/// The box that uses a job's model once it is on this Mac.
struct JobPanel: View {
    let job: Job
    let model: String
    @ObservedObject private var runner = JobRunner.shared
    @State private var text = ""
    @State private var voice = JobRunner.voices[0]
    @State private var shape = "Square"
    @State private var targeted = false
    @State private var player: AVAudioPlayer?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch job {
            case .chat: EmptyView()
            case .images, .speak: composer
            case .transcribe, .read: dropArea
            }
            if let error = runner.errors[job] {
                Text(error).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if let output = runner.outputs[job] { result(output) }
        }
        .padding(20)
        .glassCard()
        .onDisappear { player?.stop() }
    }

    private var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 14) {
            TextField(job == .images ? "Describe a picture" : "Type something to hear", text: $text, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.title3)
                .lineLimit(2...8)
            HStack {
                if job == .images {
                    Picker("Shape", selection: $shape) { ForEach(["Square", "Wide", "Tall"], id: \.self) { Text($0) } }
                        .labelsHidden().fixedSize()
                } else {
                    Picker("Voice", selection: $voice) { ForEach(JobRunner.voices, id: \.self) { Text($0) } }
                        .labelsHidden().fixedSize()
                }
                Spacer()
                if runner.running == job {
                    working
                } else {
                    Button(job == .images ? "Create" : "Speak", action: start)
                        .buttonStyle(.glassProminent)
                        .buttonBorderShape(.capsule)
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(isEmpty || runner.running != nil)
                }
            }
        }
    }

    private var dropArea: some View {
        VStack(spacing: 12) {
            if runner.running == job {
                working
            } else {
                Text(job == .read ? "Drop a photo, scan or PDF here" : "Drop a recording here").font(.title3)
                Button("Choose File…", action: chooseFile)
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                    .disabled(runner.running != nil)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 110)
        .background(.primary.opacity(targeted ? 0.08 : 0), in: .rect(cornerRadius: 14))
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { files, _ in
            guard let file = files.first, runner.running == nil else { return false }
            open(file)
            return true
        } isTargeted: { targeted = $0 }
    }

    private var working: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(runner.status).foregroundStyle(.secondary)
            Button("Stop") { runner.stop() }.buttonStyle(.glass).buttonBorderShape(.capsule)
        }
    }

    @ViewBuilder private func result(_ output: JobOutput) -> some View {
        Divider().opacity(0.5)
        switch output {
        case .text(let words):
            ScrollView { Text(words).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                .frame(maxHeight: 260)
            HStack {
                CopyButton(title: "Copy", text: { words }).buttonStyle(.glass).buttonBorderShape(.capsule)
                saveButton(Data(words.utf8), "Text.txt", .plainText)
                clearButton
            }
        case .image(let data):
            if let image = NSImage(data: data) {
                Image(nsImage: image).resizable().scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: 420)
                    .clipShape(.rect(cornerRadius: 14))
                    .accessibilityLabel("The picture you described")
            }
            HStack {
                saveButton(data, "Picture.png", .png)
                clearButton
            }
        case .audio(let data):
            HStack {
                Button("Play", systemImage: "play.fill") { play(data) }.buttonStyle(.glass).buttonBorderShape(.capsule)
                saveButton(data, "Speech.wav", .wav)
                clearButton
            }
        }
    }

    private var clearButton: some View {
        Button("Clear") {
            player?.stop()
            runner.clear(job)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
        .help("Remove this result. Anything you saved stays.")
    }

    private func saveButton(_ data: Data, _ name: String, _ type: UTType) -> some View {
        Button("Save…") {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = name
            panel.allowedContentTypes = [type]
            guard panel.runModal() == .OK, let url = panel.url else { return }
            do { try data.write(to: url, options: .atomic) } catch { NSAlert(error: error).runModal() }
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
    }

    private func start() {
        Task {
            if job == .images {
                await runner.createImage(text, shape: shape, model: model)
            } else {
                await runner.speak(text, voice: voice, model: model)
                if runner.errors[.speak] == nil, case .audio(let data)? = runner.outputs[.speak] { play(data) }
            }
        }
    }

    private func play(_ data: Data) {
        player = try? AVAudioPlayer(data: data)
        player?.play()
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = job == .read ? [.image, .pdf] : [.audio]
        if panel.runModal() == .OK, let url = panel.url { open(url) }
    }

    private func open(_ file: URL) {
        Task {
            if job == .read { await runner.read(file, model: model) } else { await runner.transcribe(file, model: model) }
        }
    }
}
