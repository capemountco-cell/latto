import SwiftUI
import LattoCore
#if os(iOS)
import AVFoundation
import UIKit
#endif

@main
struct LattoApp: App {
    @StateObject private var model = AppModel()

    init() {
        #if os(iOS)
        // Lets video keep its sound with the ring switch on, and enables Picture in Picture.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
            TorrentEngine.shared.networkChanged()
        }
        #else
        // Connections to peers die while a Mac sleeps.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            TorrentEngine.shared.networkChanged()
        }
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

        #if os(macOS)
        // The player lives in its own window and opens straight into full screen.
        Window("Latto Player", id: "player") {
            PlayerWindow()
                .environmentObject(model)
                .environmentObject(model.library)
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 720)
        #endif
    }
}

#if os(macOS)
struct PlayerWindow: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            Color.black
            if let req = model.playerRequest {
                StreamView(request: req)
                    .onAppear { DebugLog.log("PlayerWindow content appear") }
                    .id(req.id)
            }
        }
        .frame(minWidth: 640, minHeight: 360)
        .background(Color.black)
        // The request is cleared only when the window really closes. SwiftUI can
        // send onDisappear while the window animates into full screen, and clearing
        // the request then closed the player a moment after it opened.
        .background(FullScreenOnOpen(onClose: { model.playerRequest = nil }))
        .task {
            // A player window restored at launch, with nothing to play, closes itself.
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if model.playerRequest == nil { DebugLog.log("PlayerWindow empty -> dismiss"); dismiss() }
        }
    }
}

/// The player's own window, and full screen for it. The controls used to toggle
/// `NSApp.keyWindow`, which is often nil or the library window when the click lands,
/// so full screen silently did nothing.
enum PlayerFullScreen {
    static weak var window: NSWindow?

    static var isFullScreen: Bool { window?.styleMask.contains(.fullScreen) ?? false }

    /// Makes sure macOS lets this window go full screen: resizable, a primary
    /// full-screen window, and no size cap.
    static func allow(_ w: NSWindow) {
        w.styleMask.insert(.resizable)
        w.collectionBehavior.remove([.fullScreenNone, .fullScreenAuxiliary])
        w.collectionBehavior.insert([.fullScreenPrimary, .managed])
        let huge = NSSize(width: CGFloat(Float.greatestFiniteMagnitude), height: CGFloat(Float.greatestFiniteMagnitude))
        w.maxSize = huge
        w.contentMaxSize = huge
    }

    static func toggle() {
        guard let w = window ?? PlayerWindowMover.playerWindow() else {
            DebugLog.log("fullscreen: no player window")
            return
        }
        allow(w)
        if !w.isKeyWindow { w.makeKeyAndOrderFront(nil) }
        DebugLog.log("fullscreen toggle: full=\(w.styleMask.contains(.fullScreen)) behavior=\(w.collectionBehavior.rawValue) style=\(w.styleMask.rawValue)")
        w.toggleFullScreen(nil)
    }

    static func enter() {
        guard let w = window, !w.styleMask.contains(.fullScreen) else { return }
        toggle()
    }
}

/// Watches the player's window: remembers it for the full-screen controls, puts it
/// into full screen once it is on screen, and reports when it closes.
struct FullScreenOnOpen: NSViewRepresentable {
    var onClose: () -> Void = {}
    func makeNSView(context: Context) -> NSView { let v = WindowWatcher(); v.onClose = onClose; return v }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class WindowWatcher: NSView {
        private var done = false
        private var tokens: [NSObjectProtocol] = []
        var onClose: () -> Void = {}

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, !done else { return }
            done = true
            PlayerFullScreen.window = window
            window.backgroundColor = .black
            PlayerFullScreen.allow(window)
            DebugLog.log("player window attached")
            let nc = NotificationCenter.default
            tokens.append(nc.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                DebugLog.log("player NSWindow willClose")
                self?.tokens.forEach { NotificationCenter.default.removeObserver($0) }
                self?.tokens = []
                self?.onClose()
            })
            tokens.append(nc.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main) { _ in
                DebugLog.log("player NSWindow didEnterFullScreen")
            })
            tokens.append(nc.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { _ in
                DebugLog.log("player NSWindow didExitFullScreen")
            })
            // toggleFullScreen is ignored while the window is still being ordered in,
            // so wait until it is visible on screen before asking.
            enterWhenShown(window, tries: 0)
        }

        private func enterWhenShown(_ window: NSWindow, tries: Int) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self, weak window] in
                guard let self, let window else { return }
                if (window.isVisible && window.occlusionState.contains(.visible)) || tries >= 8 {
                    PlayerFullScreen.enter()
                } else {
                    self.enterWhenShown(window, tries: tries + 1)
                }
            }
        }
    }
}
#endif

struct RootView: View {
    @EnvironmentObject var model: AppModel
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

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
        .onChange(of: model.activeStream) { _, req in
            guard let req else { return }
            DebugLog.log("activeStream -> open player window")
            model.playerRequest = req
            model.activeStream = nil
            openWindow(id: "player")
        }
        #endif
        .task {
            if let auto = ProcessInfo.processInfo.environment["LATTO_AUTOPLAY"] {
                DebugLog.log("autoplay requested")
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                _ = model.openPasted(auto)
            }
            await model.loadFeatured()
            await model.library.fillMissingPosters()
        }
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
