import Foundation
import WebKit
import LattoCore

/// Reads ext.to with a real (hidden) WebKit view. ext.to sits behind a Cloudflare
/// browser check that blocks servers, but a WebKit view on the device passes it
/// like Safari does, and it shares cookies with the Browse tab.
@MainActor
final class ExtToScraper: NSObject, WKNavigationDelegate {
    static let shared = ExtToScraper()

    enum ScrapeError: LocalizedError {
        case challenge, timeout, noMagnet, busy
        var errorDescription: String? {
            switch self {
            case .challenge: return "ext.to is asking for a browser check."
            case .timeout: return "ext.to took too long to answer."
            case .noMagnet: return "No magnet link on that page."
            case .busy: return "ext.to is busy."
            }
        }
    }

    private var webView: WKWebView?
    private var loadContinuation: CheckedContinuation<Void, Error>?
    private var running = false

    private func makeWebView() -> WKWebView {
        if let webView { return webView }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let w = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
        w.customUserAgent = BrowserIdentity.userAgent
        w.navigationDelegate = self
        webView = w
        return w
    }

    func search(_ query: String) async throws -> [ScrapedRow] {
        var c = URLComponents(url: Config.extToBase.appendingPathComponent("search/"), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "q", value: query)]
        try await load(c.url!)
        let rows: [ScrapedRow]? = try await poll { [weak self] () async throws -> [ScrapedRow]? in
            guard let self else { return nil }
            let json = try await self.evaluate(Self.extractRowsJS)
            guard let data = json.data(using: .utf8), let rows = try? JSONDecoder().decode([ScrapedRow].self, from: data), !rows.isEmpty else { return nil }
            return rows
        }
        return rows ?? []
    }

    func resolveMagnet(detailPage url: URL) async throws -> MagnetLink {
        try await load(url)
        let magnet: MagnetLink? = try await poll { [weak self] () async throws -> MagnetLink? in
            guard let self else { return nil }
            let html = try await self.evaluate("document.documentElement.outerHTML")
            return MagnetExtractor.magnets(in: html).compactMap { try? MagnetLink(string: $0) }.first
        }
        guard let magnet else { throw ScrapeError.noMagnet }
        return magnet
    }

    // MARK: Plumbing

    private func load(_ url: URL) async throws {
        guard !running else { throw ScrapeError.busy }
        let w = makeWebView()
        running = true
        defer { running = false }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            loadContinuation = cont
            w.load(URLRequest(url: url, timeoutInterval: 20))
        }
    }

    /// Re-runs `attempt` every 0.75 s until it yields a value (returned), the page settles
    /// with nothing (nil), or 18 s pass (throws).
    private func poll<T>(_ attempt: @escaping () async throws -> T?) async throws -> T? {
        let deadline = Date().addingTimeInterval(18)
        var settledChecks = 0
        while Date() < deadline {
            let title = (try? await evaluate("document.title")) ?? ""
            let challenged = title.localizedCaseInsensitiveContains("just a moment") || title.localizedCaseInsensitiveContains("attention required")
            if !challenged {
                if let v = try await attempt() { return v }
                settledChecks += 1
                if settledChecks >= 6 { return nil }
            }
            try await Task.sleep(nanoseconds: 750_000_000)
        }
        let title = (try? await evaluate("document.title")) ?? ""
        if title.localizedCaseInsensitiveContains("just a moment") { throw ScrapeError.challenge }
        throw ScrapeError.timeout
    }

    private func evaluate(_ js: String) async throws -> String {
        guard let webView else { return "" }
        let value = try await webView.evaluateJavaScript(js)
        return value as? String ?? ""
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in self.finishLoad(nil) }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in self.finishLoad(error) }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in self.finishLoad(error) }
    }

    private func finishLoad(_ error: Error?) {
        guard let cont = loadContinuation else { return }
        loadContinuation = nil
        // Cloudflare's interstitial "fails" while redirecting; polling handles it.
        if let error = error as? URLError, error.code != .cancelled { cont.resume(throwing: error) } else { cont.resume() }
    }

    /// Collects result rows from the page: a title link, an optional magnet and the row's cell texts.
    static let extractRowsJS = #"""
    (() => {
      const out = [];
      const seen = new Set();
      const host = location.host;
      const isDetail = (a) => {
        if (!a || !a.href || a.href.startsWith('magnet:')) return false;
        try {
          const u = new URL(a.href);
          if (u.host !== host) return false;
          const p = u.pathname;
          if (p === '/' || p.startsWith('/search') || p.startsWith('/browse') || p.startsWith('/user') || p.startsWith('/cat')) return false;
          return (a.textContent || '').trim().length >= 6;
        } catch (e) { return false; }
      };
      const rows = Array.from(document.querySelectorAll('table tr'));
      for (const row of rows) {
        const links = Array.from(row.querySelectorAll('a')).filter(isDetail);
        if (!links.length) continue;
        const title = links.reduce((a, b) => ((b.textContent || '').trim().length > (a.textContent || '').trim().length ? b : a));
        if (seen.has(title.href)) continue;
        seen.add(title.href);
        const mag = row.querySelector('a[href^="magnet:"]');
        const cells = Array.from(row.children).map(td => (td.innerText || '').trim());
        out.push({ title: (title.getAttribute('title') || title.textContent || '').trim(), href: title.href, magnet: mag ? mag.href : null, cells });
      }
      if (!out.length) {
        for (const a of Array.from(document.querySelectorAll('a[href^="magnet:"]'))) {
          if (seen.has(a.href)) continue;
          seen.add(a.href);
          let name = '';
          try { name = new URLSearchParams(a.href.slice(a.href.indexOf('?') + 1)).get('dn') || ''; } catch (e) {}
          const box = a.closest('li, article, .card, div') || a.parentElement;
          const cells = box ? Array.from(box.querySelectorAll('span, div, td')).slice(0, 12).map(e => (e.innerText || '').trim()) : [];
          out.push({ title: name || (box ? (box.innerText || '').split('\n')[0] : 'Torrent'), href: null, magnet: a.href, cells });
        }
      }
      return JSON.stringify(out.slice(0, 60));
    })()
    """#
}

enum BrowserIdentity {
    #if os(iOS)
    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
    #else
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
    #endif
}
