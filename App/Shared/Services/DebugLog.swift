import Foundation

/// Off unless the app is launched with LATTO_DEBUG_LOG=<file path> (CI does this to
/// watch a real play-through). Appends one timestamped line per event.
enum DebugLog {
    private static let path = ProcessInfo.processInfo.environment["LATTO_DEBUG_LOG"]
    private static let start = Date()
    private static let lock = NSLock()

    static var enabled: Bool { path != nil }

    static func log(_ message: @autoclosure () -> String) {
        guard let path else { return }
        let line = String(format: "%7.2f ", Date().timeIntervalSince(start)) + message() + "\n"
        lock.lock(); defer { lock.unlock() }
        if let h = FileHandle(forWritingAtPath: path) {
            h.seekToEndOfFile()
            h.write(Data(line.utf8))
            try? h.close()
        } else {
            try? Data(line.utf8).write(to: URL(fileURLWithPath: path))
        }
    }
}
