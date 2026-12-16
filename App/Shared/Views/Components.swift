import SwiftUI
import LattoCore

/// Big glass search field (56pt) used on Home and the results header.
struct SearchField: View {
    @Binding var text: String
    var placeholder = "Search torrents or paste a magnet"
    var autofocus = false
    let onSubmit: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Theme.textTertiary)
            TextField("", text: $text, prompt: Text(placeholder).foregroundColor(Theme.textTertiary))
                .textFieldStyle(.plain)
                .focusEffectDisabled()
                .font(.system(size: 17))
                .foregroundStyle(.white)
                .focused($focused)
                .submitLabel(.search)
                .onSubmit(onSubmit)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(Theme.textTertiary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.leading, 20)
        .padding(.trailing, text.isEmpty ? 20 : 6)
        .frame(minHeight: 56)
        .background(Color.white.opacity(0.07), in: Capsule())
        .overlay(Capsule().strokeBorder(focused ? Color.white.opacity(0.35) : Theme.hairline, lineWidth: 1))
        .onAppear { if autofocus { focused = true } }
    }
}

/// Poster card for featured / library shelves.
struct PosterCard: View {
    let title: String
    let subtitle: String?
    let posterURL: String?
    var progress: Double?
    var width: CGFloat = 150

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ZStack(alignment: .bottom) {
                PosterImage(url: posterURL, title: title)
                    .frame(width: width, height: width * 1.45)
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1))
                if let progress, progress > 0 {
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.2))
                            Capsule().fill(Color.white).frame(width: g.size.width * progress)
                        }
                    }
                    .frame(height: 4)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                }
            }
            .frame(width: width, alignment: .leading)
        }
        .contentShape(Rectangle())
    }
}

struct PosterImage: View {
    let url: String?
    let title: String

    var body: some View {
        ZStack {
            LinearGradient(colors: [Theme.accent.opacity(0.55), Theme.accent2.opacity(0.35), .black], startPoint: .topLeading, endPoint: .bottomTrailing)
            Text(initials)
                .font(.system(size: 34, weight: .black))
                .foregroundStyle(.white.opacity(0.85))
            if let url, let u = URL(string: url) {
                AsyncImage(url: u) { phase in
                    if let image = phase.image { image.resizable().scaledToFill() }
                }
            }
        }
        .clipped()
    }

    private var initials: String {
        title.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).prefix(2).map { String($0.prefix(1)).uppercased() }.joined()
    }
}

/// One search result.
struct ResultRow: View {
    let result: SearchResult
    var isBestMatch = false
    let onPlay: () -> Void

    var body: some View {
        Button(action: onPlay) {
            HStack(alignment: .center, spacing: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    if isBestMatch {
                        Label("Best match", systemImage: "checkmark.seal.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Theme.accent)
                    }
                    Text(result.name)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.leading)
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    FlowTags(result: result)
                }
                Image(systemName: "play.fill")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(.black)
                    .frame(width: 48, height: 48)
                    .background(Color.white, in: Circle())
                    .accessibilityHidden(true)
            }
            .padding(16)
            .glassPanel(radius: 20)
            .contentShape(RoundedRectangle(cornerRadius: 20))
        }
        .buttonStyle(PressableStyle())
        .accessibilityLabel("\(result.name), \(ByteFormat.string(result.sizeBytes)), \(result.seeders) seeders")
        .accessibilityHint("Starts streaming")
    }
}

struct FlowTags: View {
    let result: SearchResult
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { tags }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) { primaryTags }
                Tag(text: result.source, systemImage: "antenna.radiowaves.left.and.right")
            }
        }
    }

    @ViewBuilder private var primaryTags: some View {
        if let q = result.quality { Tag(text: q, tint: .white) }
        if result.sizeBytes > 0 { Tag(text: ByteFormat.string(result.sizeBytes)) }
        Tag(text: "\(result.seeders)", systemImage: "arrow.up", tint: result.seeders > 0 ? Theme.success : Theme.textTertiary)
    }

    @ViewBuilder private var tags: some View {
        primaryTags
        Tag(text: result.source, systemImage: "antenna.radiowaves.left.and.right")
    }
}

struct PressableStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

struct SectionHeader: View {
    let title: String
    var action: (title: String, run: () -> Void)?
    var body: some View {
        HStack {
            Text(title)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.white)
            Spacer()
            if let action {
                Button(action.title, action: action.run)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(minHeight: 44)
                    .buttonStyle(.plain)
            }
        }
    }
}

/// Paste or type a magnet link / info-hash.
struct MagnetEntrySheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var invalid = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Capsule().fill(Color.white.opacity(0.15)).frame(width: 40, height: 4).frame(maxWidth: .infinity)
            VStack(alignment: .leading, spacing: 8) {
                Text("Stream a magnet link").font(.lattoTitle).foregroundStyle(.white)
                Text("Paste a magnet: link or a 40-character info-hash.")
                    .font(.lattoBody).foregroundStyle(Theme.textTertiary)
            }
            TextField("", text: $text, prompt: Text("magnet:?xt=urn:btih:…").foregroundColor(Theme.textTertiary), axis: .vertical)
                .textFieldStyle(.plain)
                .focusEffectDisabled()
                .font(.system(size: 15, design: .monospaced))
                .foregroundStyle(.white)
                .lineLimit(3...6)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .padding(16)
                .glassPanel(radius: 18)
            if invalid {
                Text("That doesn't look like a magnet link or info-hash.")
                    .font(.lattoCaption).foregroundStyle(Theme.danger)
            }
            Spacer(minLength: 0)
            VStack(spacing: 10) {
                Button("Stream") {
                    if model.openPasted(text) { dismiss() } else { invalid = true }
                }
                .buttonStyle(PillButtonStyle())
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel") { dismiss() }
                    .buttonStyle(PillButtonStyle(variant: .secondary))
            }
        }
        .padding(24)
        .background(Color(white: 0.04).ignoresSafeArea())
        .presentationDetents([.medium, .large])
        .presentationCornerRadius(Theme.sheetRadius)
        .onAppear {
            #if os(iOS)
            if let s = UIPasteboard.general.string, MagnetLink.parse(userInput: s) != nil { text = s }
            #else
            if let s = NSPasteboard.general.string(forType: .string), MagnetLink.parse(userInput: s) != nil { text = s }
            #endif
        }
    }
}
