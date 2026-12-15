import SwiftUI
import LattoCore
#if os(iOS)
import AVFoundation
#endif

@main
struct LattoApp: App {
    @StateObject private var model = AppModel()

    init() {
        #if os(iOS)
        // Lets video keep its sound with the ring switch on, and enables Picture in Picture.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .environmentObject(model.library)
                .preferredColorScheme(.dark)
                .tint(.white)
                #if os(macOS)
                .frame(minWidth: 900, minHeight: 640)
                #endif
        }
        #if os(macOS)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Open Magnet from Clipboard") {
                    model.openPasted(NSPasteboard.general.string(forType: .string))
                }
                .keyboardShortcut("v", modifiers: [.command, .shift])
            }
        }
        #endif
    }
}

struct RootView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        TabView(selection: $model.tab) {
            HomeView()
                .tabItem { Label("Home", systemImage: "play.circle.fill") }
                .tag(AppTab.home)
            BrowseView()
                .tabItem { Label("ext.to", systemImage: "globe") }
                .tag(AppTab.browse)
            LibraryView()
                .tabItem { Label("Library", systemImage: "rectangle.stack.fill") }
                .tag(AppTab.library)
            SettingsView()
                .tabItem { Label("Settings", systemImage: "gearshape.fill") }
                .tag(AppTab.settings)
        }
        .background(Color.black)
        .onOpenURL { model.open(url: $0) }
        .overlay(alignment: .top) { ToastView() }
        .overlay { if model.resolving { ResolvingOverlay() } }
        #if os(iOS)
        .fullScreenCover(item: $model.activeStream) { req in
            StreamView(request: req).environmentObject(model).environmentObject(model.library)
        }
        #else
        .sheet(item: $model.activeStream) { req in
            StreamView(request: req)
                .environmentObject(model).environmentObject(model.library)
                .frame(minWidth: 960, minHeight: 600)
        }
        #endif
        .task { await model.loadFeatured() }
    }
}

struct ToastView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        if let message = model.toast {
            Text(message)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                .background(Material.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 1))
                .padding(.horizontal, 24)
                .padding(.top, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
                .onTapGesture { model.toast = nil }
                .animation(.spring(duration: 0.35), value: model.toast)
        }
    }
}

struct ResolvingOverlay: View {
    var body: some View {
        ZStack {
            Color.black.opacity(0.7).ignoresSafeArea()
            VStack(spacing: 16) {
                ProgressView().tint(.white).scaleEffect(1.3)
                Text("Getting the magnet link from ext.to…")
                    .font(.lattoBody)
                    .foregroundStyle(Theme.textSecondary)
            }
            .padding(28)
            .glassPanel()
        }
    }
}
