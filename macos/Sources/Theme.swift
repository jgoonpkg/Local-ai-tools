import SwiftUI

enum Appearance: String, CaseIterable {
    case system, light, dark

    var name: String {
        switch self {
        case .system: "Match Mac"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    /// Set on the whole app, so alerts and Settings follow along too.
    @MainActor func apply() {
        NSApplication.shared.appearance =
            switch self {
            case .system: nil
            case .light: NSAppearance(named: .aqua)
            case .dark: NSAppearance(named: .darkAqua)
            }
    }
}

enum Theme: String, CaseIterable {
    case glass, indigo, midnight, ocean, forest, sunset, rose, graphite

    var name: String { rawValue.capitalized }

    var accent: Color { palette?.main ?? .accentColor }

    /// Deep, main and end colour of the backdrop. Nil means the see-through window.
    var palette: Palette? {
        switch self {
        case .indigo: Palette(0x1A1F57, 0x5C45C7, 0x1A6BB8)
        case .midnight: Palette(0x080A1A, 0x142152, 0x293370)
        case .rose: Palette(0x401233, 0xA83D7A, 0x804CAD)
        case .ocean: Palette(0x08264C, 0x0D66A8, 0x0F808F)
        case .sunset: Palette(0x3D1447, 0xA8386B, 0xBD5C33)
        case .forest: Palette(0x0A2B29, 0x1F6647, 0x5C752E)
        case .graphite: Palette(0x1A1C21, 0x454A57, 0x5C6370)
        case .glass: nil
        }
    }
}

struct Palette: Equatable {
    let deep, main, end: Color

    init(_ deep: Int, _ main: Int, _ end: Int) {
        func color(_ hex: Int) -> Color {
            Color(red: Double(hex >> 16) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
        }
        (self.deep, self.main, self.end) = (color(deep), color(main), color(end))
    }

    /// One diagonal sweep.
    func mesh(_ scheme: ColorScheme) -> [Color] {
        if scheme == .light {
            let pale = main.mix(with: .white, by: 0.88)
            let soft = main.mix(with: .white, by: 0.76)
            let mid = main.mix(with: .white, by: 0.62)
            let last = end.mix(with: .white, by: 0.58)
            return [.white, pale, soft, pale, soft, mid, soft, mid, last]
        }
        // Darker than the swatch, so small grey text stays readable.
        let dark = deep.mix(with: .black, by: 0.35)
        let soft = deep.mix(with: main, by: 0.3)
        let mid = main.mix(with: .black, by: 0.4)
        let last = end.mix(with: .black, by: 0.4)
        return [dark, deep, soft, deep, soft, mid, soft, mid, last]
    }
}

/// Slow, soft colour. Holds still when Reduce Motion is on.
struct ThemeBackdrop: View {
    let palette: Palette
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var activeState

    var body: some View {
        let colors = palette.mesh(scheme)
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion || activeState == .inactive)) { context in
            let time = reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate
            MeshGradient(width: 3, height: 3, points: points(time), colors: colors)
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.8), value: colors)
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }

    /// Edges stay put; only the middle points drift.
    private func points(_ time: Double) -> [SIMD2<Float>] {
        func drift(_ speed: Double, _ offset: Double) -> Float { Float(0.5 + 0.16 * sin(time * speed + offset)) }
        return [
            [0, 0], [drift(0.31, 0), 0], [1, 0],
            [0, drift(0.23, 1)], [drift(0.27, 2), drift(0.37, 3)], [1, drift(0.29, 4)],
            [0, 1], [drift(0.25, 5), 1], [1, 1],
        ]
    }
}

struct ThemeSection: View {
    @AppStorage("lai_ui_appearance") private var appearance = Appearance.system
    @AppStorage("lai_ui_theme") private var theme = Theme.glass

    var body: some View {
        Section("Theme") {
            Picker("Appearance", selection: $appearance) {
                ForEach(Appearance.allCases, id: \.self) { Text($0.name) }
            }
            .pickerStyle(.segmented)
            .onChange(of: appearance) { appearance.apply() }
            HStack { ForEach(Theme.allCases, id: \.self) { swatch($0).frame(maxWidth: .infinity) } }
                .padding(.vertical, 6)
        }
    }

    private func swatch(_ option: Theme) -> some View {
        Button {
            theme = option
        } label: {
            VStack(spacing: 6) {
                Circle()
                    .fill(
                        option.palette.map {
                            AnyShapeStyle(
                                LinearGradient(colors: [$0.deep, $0.main, $0.end], startPoint: .topLeading, endPoint: .bottomTrailing))
                        }
                            ?? AnyShapeStyle(.background)
                    )
                    .overlay { Circle().strokeBorder(.separator) }
                    .frame(width: 34, height: 34)
                    .padding(4)
                    .overlay { if theme == option { Circle().strokeBorder(.primary, lineWidth: 2) } }
                Text(option.name).font(.caption)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(theme == option ? .isSelected : [])
    }
}
