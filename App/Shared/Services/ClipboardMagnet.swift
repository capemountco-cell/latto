import Foundation
import LattoCore
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Whether the clipboard holds something to stream, so "Paste magnet link" is shown
/// only when it would work.
///
/// Mac: the clipboard is read and parsed, so the button shows only for a real magnet
/// link or info-hash.
///
/// iPhone: reading the clipboard makes iOS ask "Allow Paste?", so the check uses iOS's
/// silent link detection instead (it reports *that* there's a link, not what it is).
/// The tap then reads and parses it; if it isn't a magnet, the button hides until the
/// clipboard changes.
@MainActor
final class ClipboardMagnet: ObservableObject {
    @Published private(set) var available = false
    private var lastChange = -1
    private var rejectedChange = -1

    func refresh() {
        #if os(iOS)
        let pb = UIPasteboard.general
        let change = pb.changeCount
        guard change != lastChange else { return }
        lastChange = change
        guard change != rejectedChange, pb.hasStrings || pb.hasURLs else {
            available = false
            return
        }
        // Key-path form (iOS 15+): \.links is the data-detector link pattern.
        // Neither reveals the text, so iOS doesn't ask "Allow Paste?".
        let patterns: Set<PartialKeyPath<UIPasteboard.DetectedValues>> = [\.probableWebURL, \.links]
        pb.detectPatterns(for: patterns) { [weak self] result in
            let found = (try? result.get())?.isEmpty == false
            DispatchQueue.main.async {
                guard let self, UIPasteboard.general.changeCount == change else { return }
                self.available = found
            }
        }
        #else
        let pb = NSPasteboard.general
        guard pb.changeCount != lastChange else { return }
        lastChange = pb.changeCount
        available = Self.magnet(in: pb.string(forType: .string)) != nil
        #endif
    }

    /// Reads the clipboard (the user tapped, so on iPhone this is when iOS may ask)
    /// and returns the magnet text, or nil if what's there isn't one.
    func take() -> String? {
        #if os(iOS)
        let pb = UIPasteboard.general
        let text = pb.string ?? pb.url?.absoluteString
        #else
        let pb = NSPasteboard.general
        let text = pb.string(forType: .string)
        #endif
        if let m = Self.magnet(in: text) { return m }
        rejectedChange = pb.changeCount
        available = false
        return nil
    }

    static func magnet(in text: String?) -> String? {
        guard let t = text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty, t.count < 20_000,
              MagnetLink.parse(userInput: t) != nil else { return nil }
        return t
    }
}
