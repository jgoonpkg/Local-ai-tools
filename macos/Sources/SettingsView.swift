import SwiftUI

enum Pane: String, CaseIterable, Identifiable {
    case general = "General"
    case models = "Models"
    case runtime = "Runtime"
    case main = "Main Model"
    case router = "Router"
    case embedder = "Embedder"
    case extra = "Other Models"
    case logs = "Logs"

    static let simple: [Pane] = [.models, .general, .logs]
    static let advanced: [Pane] = [.main, .embedder, .router, .extra, .runtime]

    var id: Self { self }
    var icon: String {
        switch self {
        case .general: "gearshape"
        case .models: "sparkles"
        case .runtime: "terminal"
        case .main: "cpu"
        case .router: "arrow.triangle.branch"
        case .embedder: "square.grid.3x3"
        case .extra: "plus.square.on.square"
        case .logs: "doc.text.magnifyingglass"
        }
    }
}

struct SettingsView: View {
    @ObservedObject var manager: ServerManager
    @AppStorage("lai_ui_pane") private var pane = Pane.models
    @AppStorage("lai_ui_theme") private var theme = Theme.glass
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        NavigationSplitView {
            List(selection: $pane) {
                ForEach(Pane.simple) { Label($0.rawValue, systemImage: $0.icon) }
                Section("Advanced") {
                    ForEach(Pane.advanced) { Label($0.rawValue, systemImage: $0.icon) }
                }
            }
            .navigationSplitViewColumnWidth(min: 160, ideal: 180)
        } detail: {
            detail
                .navigationTitle(pane.rawValue)
                .toolbar { toolbar }
                .toolbar(removing: .title)  // scrolled content would run through it
        }
        .frame(minWidth: 760, minHeight: 520)
        .tint(theme.palette?.main)
    }

    @ViewBuilder private var detail: some View {
        if pane == .logs {
            LogsView(manager: manager)
        } else if pane == .models {
            ModelPickerPane(manager: manager)
        } else {
            Form {
                switch pane {
                case .general: general
                case .models, .logs: EmptyView()
                case .runtime: runtime
                case .main: mainModel
                case .router: router
                case .embedder: embedder
                case .extra: ExtraModelsPane(manager: manager)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .scrollEdgeEffectStyle(.soft, for: .top)
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarSpacer(.flexible)

        ToolbarItem {
            HStack(spacing: 6) {
                statusDot("Main Model", manager.mainStatus)
                if manager.routerEnabled { statusDot("Router", manager.routerStatus) }
                if manager.embedEnabled { statusDot("Embedder", manager.embedderStatus) }
                Text(manager.memorySummary)
                    .font(.caption.monospacedDigit())
                    .contentTransition(.numericText())
                    .animation(.default, value: manager.memorySummary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .glassEffect(.regular.tint(readoutTint), in: .capsule)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(readoutLabel)
        }
        .sharedBackgroundVisibility(.hidden)

        ToolbarSpacer(.fixed)

        ToolbarItem {
            let off = manager.overallStatus == .offline
            Button(off ? "Start All" : "Stop All", systemImage: off ? "power" : "stop.fill") {
                if off { manager.startStack() } else { manager.stopStack() }
            }
            .help(off ? "Start all enabled servers" : "Stop all servers")
            .disabled(manager.isQuitting)
        }
    }

    private func statusDot(_ name: String, _ status: ServerStatus) -> some View {
        StatusDot(status: status)
            .help("\(name): \(status.rawValue)")
    }

    private var readoutTint: Color? {
        let strength = reduceTransparency ? 0.55 : 0.3
        return manager.overallStatus == .offline ? nil : manager.overallStatus.color.opacity(strength)
    }

    /// Color is never the only signal.
    private var readoutLabel: String {
        var parts = ["Main Model \(manager.mainStatus.rawValue)"]
        if manager.routerEnabled { parts.append("Router \(manager.routerStatus.rawValue)") }
        if manager.embedEnabled { parts.append("Embedder \(manager.embedderStatus.rawValue)") }
        return (parts + [manager.memorySummary]).joined(separator: ", ")
    }

    // MARK: Panes

    @ViewBuilder private var general: some View {
        Section("Profiles") {
            LabeledContent("Preset") {
                PresetPicker(manager: manager).frame(width: 280)
            }
            PresetEditor(manager: manager)
            if !manager.statusMessage.isEmpty {
                Text(manager.statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        ThemeSection()
        Section("Lifecycle") {
            Toggle("Auto-start on launch", isOn: $manager.autoStartOnLaunch)
            Toggle("Stop servers on quit", isOn: $manager.stopOnQuit)
        }
        Section("Network") {
            Toggle("Allow LAN connections (bind 0.0.0.0)", isOn: $manager.allowLAN)
            if manager.allowLAN, let ip = manager.localIPAddress() {
                LabeledContent("LAN IP") {
                    Text(ip).monospaced().textSelection(.enabled)
                }
            }
        }
    }

    @ViewBuilder private var runtime: some View {
        Section("Runtime & Backend") {
            pathRow("Python", text: $manager.pythonPath, prompt: "~/local-ai/.venv/bin/python") {
                manager.pickFile(title: "Select Python Executable") { manager.pythonPath = $0 }
            }
            Picker("Server module", selection: $manager.serverModule) {
                Text("mlx_vlm.server (LM + Embedder + APC)").tag("mlx_vlm.server")
                Text("mlx_lm.server (Text LLM only)").tag("mlx_lm.server")
            }
            pathRow("Logs folder", text: $manager.logsDir, prompt: "~/local-ai/logs") {
                manager.pickFolder(title: "Select Logs Folder") { manager.logsDir = $0 }
            }
        }
    }

    @ViewBuilder private var mainModel: some View {
        Section("Model") {
            pathRow("Path or HF repo ID", text: $manager.mainModel, prompt: "~/local-ai/models/main-lm") {
                manager.pickFolder(title: "Select Main Model Folder") { manager.mainModel = $0 }
            }
            field("Port", text: $manager.mainPort, prompt: "8080")
        }
        if manager.serverModule == "mlx_vlm.server" {
            Section {
                choice(
                    "Longest answer", "Longer answers take more time and memory. Never more than half of what it can read at once.",
                    $manager.maxTokens, [("auto", "Automatic"), ("2048", "Short"), ("4096", "Medium"), ("8192", "Long")]
                )
                .help("Max tokens. Automatic is a quarter of the KV size, up to 8,192. Apps that send their own limit still use it.")
                field(
                    "How much it can read at once", "In tokens, about ¾ of a word each. Higher uses more memory.",
                    text: $manager.mainKVSize, prompt: "24576"
                )
                .help("KV size (--max-kv-size)")
                .disabled(manager.fullContext)
                Toggle(isOn: $manager.fullContext) {
                    Text("Full context")
                    Text(
                        "Reads as much as the model was built for. A very long text can take many minutes, and a big model can still run out of memory."
                    )
                }
                .help("Uses the model's own limit when it is a folder on this Mac, and waits up to 2 hours for it to finish reading.")
                if manager.fullContext {
                    field(
                        "Read this much at a time",
                        "In tokens. Empty picks a size for this Mac's memory. Higher can be faster; lower it if memory runs out.",
                        text: $manager.readChunkSize, prompt: "Automatic (\(readChunk("")))"
                    )
                    .help("Prefill step size (--prefill-step-size)")
                }
                field(
                    "Thinking limit", "In tokens. Higher lets it think longer before it answers, which is slower.",
                    text: $manager.thinkingBudget, prompt: "1024"
                )
                .help("Thinking budget (--thinking-budget)")
                Toggle(isOn: $manager.apcEnabled) {
                    Text("Remember the chat for faster replies")
                    Text(manager.fullContext ? "Off while full context is on." : "Follow-up messages don't read the whole chat again.")
                }
                .disabled(manager.fullContext)
                .help("APC: prefix cache, 64 blocks")
            } header: {
                Text("Answers")
            } footer: {
                Text("Stop and start the main model to apply changes.")
            }
        }
        Section("Advanced") {
            if manager.serverModule == "mlx_vlm.server" {
                choice(
                    "Memory saver", "Stores the chat in less memory. Stronger can make answers slightly worse.",
                    $manager.kvBits, [("", "Off"), ("8", "Light"), ("4", "Strong")]
                )
                .help("KV bits (--kv-bits). Light is 8-bit, Strong is 4-bit.")
            }
            field("Extra flags", text: $manager.mainExtraFlags, prompt: "e.g. --draft-model …")
        }
    }

    @ViewBuilder private var router: some View {
        Section {
            Toggle("Enable decision / router server", isOn: $manager.routerEnabled)
        }
        if manager.routerEnabled {
            Section("Model") {
                pathRow("Path or HF repo ID", text: $manager.routerModel, prompt: "~/local-ai/models/router") {
                    manager.pickFolder(title: "Select Router Model Folder") { manager.routerModel = $0 }
                }
                field("Port", text: $manager.routerPort, prompt: "8081")
                if manager.serverModule == "mlx_vlm.server" {
                    field(
                        "How much it can read at once", "In tokens. Higher uses more memory.", text: $manager.routerKVSize, prompt: "8192"
                    )
                    .help("KV size (--max-kv-size)")
                }
                field("Extra flags", text: $manager.routerExtraFlags, prompt: "Optional CLI flags")
            }
        }
    }

    @ViewBuilder private var embedder: some View {
        Section {
            Toggle("Enable embedder server", isOn: $manager.embedEnabled)
        }
        if manager.embedEnabled {
            Section("Model") {
                pathRow("Path or HF repo ID", text: $manager.embedModel, prompt: "~/local-ai/models/embedder") {
                    manager.pickFolder(title: "Select Embedder Model Folder") { manager.embedModel = $0 }
                }
                field("Port", text: $manager.embedPort, prompt: "8082")
                field("Extra flags", text: $manager.embedExtraFlags, prompt: "Optional CLI flags")
            }
        }
    }

    private func field(_ title: String, _ detail: String? = nil, text: Binding<String>, prompt: String) -> some View {
        LabeledContent {
            TextField(title, text: text, prompt: Text(prompt))
                .labelsHidden()
                .multilineTextAlignment(.trailing)
        } label: {
            Text(title)
            if let detail { Text(detail) }
        }
    }

    private func choice(_ title: String, _ detail: String, _ value: Binding<String>, _ options: [(tag: String, name: String)]) -> some View
    {
        Picker(selection: value) {
            ForEach(options, id: \.tag) { Text($0.name).tag($0.tag) }
            // A value set in stack.json or an older version stays visible and selected.
            if !options.contains(where: { $0.tag == value.wrappedValue }) {
                Text("Custom (\(value.wrappedValue))").tag(value.wrappedValue)
            }
        } label: {
            Text(title)
            Text(detail)
        }
    }

    private func pathRow(_ title: String, text: Binding<String>, prompt: String, browse: @escaping () -> Void) -> some View {
        LabeledContent(title) {
            TextField(title, text: text, prompt: Text(prompt))
                .labelsHidden()
                .multilineTextAlignment(.trailing)
            Button("Browse…", action: browse)
        }
    }
}

// MARK: - Logs

enum LogSeverity: String, CaseIterable {
    case error = "Error"
    case warn = "Warn"
    case info = "Info"

    var color: Color {
        switch self {
        case .error: .red
        case .warn: .orange
        case .info: .blue
        }
    }
}

struct LogLine: Identifiable, Equatable {
    let id: Int  // byte offset in the file, stable while the log only grows
    let text: String
    let severity: LogSeverity

    /// Lines without a level marker (traceback frames, wrapped output) keep the previous line's severity.
    static func parse(_ content: String, startingAt offset: Int) -> [LogLine] {
        var offset = offset
        var severity = LogSeverity.info
        var lines: [LogLine] = []
        for raw in content.split(separator: "\n", omittingEmptySubsequences: false) {
            let text = String(raw)
            if ["ERROR", "CRITICAL"].contains(where: { text.contains(" - \($0) - ") || text.hasPrefix("\($0):") })
                || text.hasPrefix("Traceback")
            {
                severity = .error
            } else if text.contains(" - WARNING - ") || text.hasPrefix("WARNING:") || text.contains("Warning: ") {
                severity = .warn
            } else if ["INFO", "DEBUG"].contains(where: { text.contains(" - \($0) - ") || text.hasPrefix("\($0):") }) {
                severity = .info
            }
            if !text.isEmpty { lines.append(LogLine(id: offset, text: text, severity: severity)) }
            offset += raw.utf8.count + 1
        }
        return lines
    }

    /// Muted timestamp, then the message tinted by severity (info lines only tint the level word).
    var styled: AttributedString {
        var stamp = AttributedString()
        var rest = text[...]
        if text.first?.isNumber == true, let dash = text.range(of: " - ") {
            stamp = AttributedString(text[..<dash.upperBound])
            stamp.foregroundColor = .secondary
            rest = text[dash.upperBound...]
        }
        var message = AttributedString(rest)
        if severity != .info {
            message.foregroundColor = severity.color
        } else if let level = message.range(of: "INFO") {
            message[level].foregroundColor = .blue.opacity(0.8)
        }
        return stamp + message
    }

    #if DEBUG
        static let selfCheck: Void = {
            let lines = parse("INFO: up\nTraceback (most recent call last):\n  File x\n2026 - WARNING - error=1\n", startingAt: 0)
            assert(lines.map(\.severity) == [.info, .error, .error, .warn])
            assert(lines[1].id == 9)
            assert(String(lines[3].styled.characters) == lines[3].text)  // styling never alters the text
        }()
    #endif

    static let tailBytes = 524_288

    /// Reads at most the last `tailBytes`, off the main actor.
    static func tail(of path: String) async -> [LogLine]? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > UInt64(tailBytes) ? size - UInt64(tailBytes) : 0
        try? handle.seek(toOffset: start)
        var data = (try? handle.readToEnd()) ?? Data()
        var offset = Int(start)
        // Drop the partial first line so the cut never lands mid-character.
        if start > 0, let newline = data.firstIndex(of: 0x0A) {
            offset += data.distance(from: data.startIndex, to: newline) + 1
            data = data[data.index(after: newline)...]
        }
        return parse(String(decoding: data, as: UTF8.self), startingAt: offset)
    }
}

private struct ScrollState: Equatable {
    let offset, contentHeight, viewHeight, topInset, bottomInset, distanceFromBottom: CGFloat
}

/// Remembers recent wheel, trackpad and key events, so layout corrections never count as scrolling.
private final class ScrollInput {
    private var last = Date.distantPast
    private var monitor: Any?

    /// A held button covers scroller drags, which run their own event loop.
    /// Button state is system-wide, so it only counts while this app is active.
    var isActive: Bool {
        (NSApp.isActive && NSEvent.pressedMouseButtons != 0) || Date.now.timeIntervalSince(last) < 0.5
    }

    func start() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .keyDown]) { [weak self] event in
            self?.last = .now
            return event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

private struct LogsView: View {
    @ObservedObject var manager: ServerManager
    @State private var lines: [LogLine] = []
    @State private var missing = false
    @State private var search = ""
    @State private var shown = Set(LogSeverity.allCases)
    @State private var liveTail = true
    @State private var hideHealth = false
    @State private var input = ScrollInput()

    private var path: String { manager.expand(manager.logsDir) + "/\(manager.selectedLogTab).log" }

    private var filtered: [LogLine] {
        lines.filter {
            shown.contains($0.severity) && !(hideHealth && $0.text.contains("GET /health"))
                && (search.isEmpty || $0.text.localizedCaseInsensitiveContains(search))
        }
    }

    private var isFiltering: Bool {
        shown.count < LogSeverity.allCases.count || hideHealth || !search.isEmpty
    }

    private var filterSummary: String {
        var parts: [String] = []
        if shown.count < LogSeverity.allCases.count {
            let levels = LogSeverity.allCases.filter(shown.contains).map(\.rawValue)
            parts.append(levels.isEmpty ? "no levels" : levels.joined(separator: ", "))
        }
        if hideHealth { parts.append("no /health") }
        if !search.isEmpty { parts.append("“\(search)”") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        let visible = filtered
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(visible) { line in
                        Text(line.styled)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(EdgeInsets(top: 12, leading: 20, bottom: 12, trailing: 12))
            }
            // Pause on a move up that the user made: new lines, filtering and resizing change a height,
            // and layout settling after them has no input behind it.
            .onScrollGeometryChange(for: ScrollState.self) { g in
                ScrollState(
                    offset: g.contentOffset.y, contentHeight: g.contentSize.height,
                    viewHeight: g.containerSize.height, topInset: g.contentInsets.top,
                    bottomInset: g.contentInsets.bottom,
                    distanceFromBottom: g.contentSize.height + g.contentInsets.bottom - g.visibleRect.maxY)
            } action: { old, new in
                if liveTail, input.isActive, new.contentHeight == old.contentHeight, new.viewHeight == old.viewHeight,
                    new.topInset == old.topInset, new.bottomInset == old.bottomInset,
                    new.offset < old.offset, new.distanceFromBottom > 40
                {
                    liveTail = false
                } else if !input.isActive, new.distanceFromBottom > 40 {
                    // A long jump lands on estimated row heights; correct it once they are real.
                    follow(proxy)
                }
            }
            .scrollEdgeEffectStyle(.soft, for: .top)
            .safeAreaBar(edge: .top) { filterBar(visible) }
            .safeAreaBar(edge: .bottom) {
                if !liveTail || isFiltering { statusBar(visible.count) }
            }
            .overlay {
                if visible.isEmpty {
                    Text(missing ? "No log file at \(path)" : lines.isEmpty ? "Log is empty" : "No matching lines")
                        .foregroundStyle(.secondary)
                }
            }
            .onChange(of: visible.last?.id) { follow(proxy) }
            .onChange(of: liveTail) { follow(proxy) }
            // The bottom bar takes room from the tail, so scroll again once it is laid out.
            .onChange(of: isFiltering) { Task { follow(proxy) } }
        }
        .onAppear { input.start() }
        .onDisappear { input.stop() }
        .searchable(text: $search, prompt: "Filter log")
        // Line ids are byte offsets, so one past the cap means the head was cut off.
        .navigationSubtitle((lines.last?.id ?? 0) >= LogLine.tailBytes ? "Last 512 KB" : "")
        .task(id: path) {
            #if DEBUG
                _ = LogLine.selfCheck
            #endif
            lines = []
            liveTail = true  // a paused offset means nothing in a different log
            while !Task.isCancelled {
                let latest = await LogLine.tail(of: path)
                if Task.isCancelled { break }
                missing = latest == nil
                // Frozen while paused, so the tail cap can't shift the text being read.
                if liveTail || lines.isEmpty, lines != latest ?? [] { lines = latest ?? [] }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func follow(_ proxy: ScrollViewProxy) {
        if liveTail, let id = filtered.last?.id { proxy.scrollTo(id, anchor: .bottom) }
    }

    private func filterBar(_ visible: [LogLine]) -> some View {
        // Two rows, because one is wider than the smallest window.
        VStack(spacing: 0) {
            Picker("Log", selection: $manager.selectedLogTab) {
                Text("Server").tag("server")
                Text("Router").tag("router")
                Text("Embedder").tag("embedder")
                Text("Jobs").tag("jobs")
            }
            .help("Jobs is for the Images, Transcribe, Speak and Read models")
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            HStack(spacing: 8) {
                ForEach(LogSeverity.allCases, id: \.self) { severity in
                    Toggle(
                        severity.rawValue,
                        isOn: Binding(
                            get: { shown.contains(severity) },
                            set: { if $0 { shown.insert(severity) } else { shown.remove(severity) } }
                        )
                    )
                    .toggleStyle(.button)
                    .tint(severity.color)
                    .fixedSize()
                }

                Toggle("Hide /health", systemImage: "heart.slash", isOn: $hideHealth)
                    .toggleStyle(.button)
                    .help("Hide GET /health lines")

                Spacer()

                Toggle("Live Tail", systemImage: "arrow.down.to.line", isOn: $liveTail)
                    .toggleStyle(.button)
                    .tint(liveTail ? Color.accentColor : nil)
                    .foregroundStyle(liveTail ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .help("Scroll up to pause; turn on to jump to the newest line")
                CopyButton(title: "Copy All", text: { visible.map(\.text).joined(separator: "\n") })
                    .help("Copy the lines shown")
                    .disabled(visible.isEmpty)
                Menu("More", systemImage: "ellipsis") {
                    Button("Clear Log") {
                        manager.clearCurrentLog()
                        lines = []
                    }
                    Button("Open Logs in Finder") { manager.openLogsInFinder() }
                }
                .menuIndicator(.hidden)
                .fixedSize()
            }
            .labelStyle(.iconOnly)
            .controlSize(.small)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .glassEffect(.regular, in: .capsule)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
    }

    private func statusBar(_ count: Int) -> some View {
        HStack(spacing: 10) {
            Text("\(count) of \(lines.count) lines")
                .monospacedDigit()
                .contentTransition(.numericText())
                .animation(.default, value: count)
            if isFiltering {
                Text(filterSummary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if !liveTail {
                Button("Resume Live Tail") { liveTail = true }
                    .fontWeight(.semibold)
            }
            if isFiltering {
                Button("Clear Filters") {
                    shown = Set(LogSeverity.allCases)
                    hideHealth = false
                    search = ""
                }
            }
        }
        .font(.caption)
        .buttonStyle(.borderless)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .glassEffect(.regular, in: .capsule)
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
    }
}
