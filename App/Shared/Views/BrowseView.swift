import SwiftUI
import WebKit
import LattoCore

/// ext.to inside the app. Any magnet link tapped on the page starts streaming
/// instead of leaving the app; .torrent downloads open the same way.
@MainActor
final class BrowserModel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    @Published var progress: Double = 0
    @Published var host = "ext.to"
    let webView: WKWebView
    var onMagnet: ((MagnetLink) -> Void)?
    var onTorrentData: ((Data, URL) -> Void)?
    private var observations: [NSKeyValueObservation] = []

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        #if os(iOS)
        config.allowsInlineMediaPlayback = true
        #endif
        webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = BrowserIdentity.userAgent
        webView.allowsBackForwardNavigationGestures = true
        #if os(iOS)
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black
        #endif
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        observations = [
            webView.observe(\.estimatedProgress) { [weak self] w, _ in Task { @MainActor in self?.progress = w.estimatedProgress } },
            webView.observe(\.isLoading) { [weak self] w, _ in Task { @MainActor in self?.isLoading = w.isLoading } },
            webView.observe(\.canGoBack) { [weak self] w, _ in Task { @MainActor in self?.canGoBack = w.canGoBack } },
            webView.observe(\.canGoForward) { [weak self] w, _ in Task { @MainActor in self?.canGoForward = w.canGoForward } },
            webView.observe(\.url) { [weak self] w, _ in Task { @MainActor in self?.host = w.url?.host ?? "ext.to" } },
        ]
        home()
    }

    func home() { webView.load(URLRequest(url: Config.extToBase)) }
    func search(_ q: String) {
        var c = URLComponents(url: Config.extToBase.appendingPathComponent("search/"), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "q", value: q)]
        webView.load(URLRequest(url: c.url!))
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = navigationAction.request.url else { return .allow }
        if url.scheme?.lowercased() == "magnet" {
            if let m = try? MagnetLink(string: url.absoluteString) { onMagnet?(m) }
            return .cancel
        }
        if url.pathExtension.lowercased() == "torrent" {
            fetchTorrent(url)
            return .cancel
        }
        if navigationAction.targetFrame == nil {
            // target=_blank: keep same-site pages in this view, drop pop-under ads.
            let site = Config.extToBase.host ?? "ext.to"
            if url.host == site || url.host?.hasSuffix("." + site) == true {
                webView.load(URLRequest(url: url))
            }
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if navigationResponse.response.mimeType == "application/x-bittorrent", let url = navigationResponse.response.url {
            fetchTorrent(url)
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        nil
    }

    private func fetchTorrent(_ url: URL) {
        Task { [weak self] in
            guard let self else { return }
            var req = URLRequest(url: url, timeoutInterval: 20)
            req.setValue(BrowserIdentity.userAgent, forHTTPHeaderField: "User-Agent")
            let cookies = await self.webView.configuration.websiteDataStore.httpCookieStore.allCookies()
            let header = HTTPCookie.requestHeaderFields(with: cookies.filter { url.host?.hasSuffix($0.domain.trimmingCharacters(in: CharacterSet(charactersIn: "."))) == true })
            for (k, v) in header { req.setValue(v, forHTTPHeaderField: k) }
            if let (data, _) = try? await URLSession.shared.data(for: req) { self.onTorrentData?(data, url) }
        }
    }
}

struct WebViewHost: View {
    let webView: WKWebView
    var body: some View { Representable(webView: webView) }

    #if os(iOS)
    struct Representable: UIViewRepresentable {
        let webView: WKWebView
        func makeUIView(context: Context) -> WKWebView { webView }
        func updateUIView(_ uiView: WKWebView, context: Context) {}
    }
    #else
    struct Representable: NSViewRepresentable {
        let webView: WKWebView
        func makeNSView(context: Context) -> WKWebView { webView }
        func updateNSView(_ nsView: WKWebView, context: Context) {}
    }
    #endif
}

struct BrowseView: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var browser = BrowserModel()
    @State private var query = ""

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 12) {
                HStack(spacing: 10) {
                    GlassIconButton(systemName: "chevron.left", label: "Back") { browser.webView.goBack() }
                        .disabled(!browser.canGoBack).opacity(browser.canGoBack ? 1 : 0.4)
                    GlassIconButton(systemName: "chevron.right", label: "Forward") { browser.webView.goForward() }
                        .disabled(!browser.canGoForward).opacity(browser.canGoForward ? 1 : 0.4)
                    Spacer()
                    VStack(spacing: 2) {
                        Eyebrow(text: "Browsing")
                        Text(browser.host).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
                    }
                    Spacer()
                    GlassIconButton(systemName: browser.isLoading ? "xmark" : "arrow.clockwise", label: browser.isLoading ? "Stop" : "Reload") {
                        if browser.isLoading { browser.webView.stopLoading() } else { _ = browser.webView.reload() }
                    }
                    GlassIconButton(systemName: "house", label: "ext.to home") { browser.home() }
                }
                SearchField(text: $query, placeholder: "Search ext.to") {
                    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !q.isEmpty { browser.search(q) }
                }
                Text("Tap any magnet link on the page and Latto streams it.")
                    .font(.lattoCaption)
                    .foregroundStyle(Theme.textTertiary)
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 10)
            .background(Color.black)
            ZStack(alignment: .top) {
                WebViewHost(webView: browser.webView)
                if browser.isLoading {
                    GeometryReader { g in
                        Rectangle().fill(Theme.accent).frame(width: g.size.width * browser.progress, height: 2)
                    }
                    .frame(height: 2)
                }
            }
        }
        .background(Color.black.ignoresSafeArea())
        .onAppear {
            browser.onMagnet = { m in
                Haptics.tap()
                model.play(magnet: m)
            }
            browser.onTorrentData = { data, _ in
                guard let parsed = try? TorrentInfo.parseTorrentFile(data) else {
                    model.show("That download wasn't a valid .torrent file.")
                    return
                }
                PieceStore.saveInfo(parsed.info.rawInfo, directory: TorrentEngine.shared.cacheRoot.appendingPathComponent(parsed.info.infoHashHex, isDirectory: true))
                model.play(magnet: MagnetLink(infoHash: parsed.info.infoHash, displayName: parsed.info.name, trackers: parsed.trackers, webSeeds: parsed.webSeeds),
                           title: parsed.info.name, sizeBytes: parsed.info.totalLength)
            }
        }
    }
}
