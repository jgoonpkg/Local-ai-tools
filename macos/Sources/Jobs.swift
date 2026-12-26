import SwiftUI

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
            return
                "Set Up downloads a model, makes it your main model and checks that it answers. Test checks again. Your other models stay on disk. "
                + "Apps that ask for a model by its folder, such as OpenCode, need the new path in their settings."
        case .images, .transcribe, .speak, .read:
            return "Other apps on this Mac, such as Pocketknife, can use this while Local AI is open. It uses memory only while it works. "
                + "Test runs a tiny job to check that it works."
        }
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
                Button {
                    withAnimation(reduceMotion ? nil : .smooth(duration: 0.3)) { selection = job }
                } label: {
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
