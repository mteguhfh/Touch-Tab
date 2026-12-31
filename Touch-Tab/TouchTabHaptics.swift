import Cocoa

/// Haptic tick on every app step plus a plain text finger trace.
///
/// Fork addition: the upstream app switches apps silently. This adds a short
/// haptic tick for every step and appends the touches seen by the gesture
/// recognizer to `~/touch-tab-fingers.log`, one line per event.
enum TouchTabHaptics {
    private static let logURL = FileManager.default
        .homeDirectoryForCurrentUser
        .appendingPathComponent("touch-tab-fingers.log")
    private static let logQueue = DispatchQueue(label: "local.touchtab.fingers-log")
    private static let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    static func step() {
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
    }

    static func touches(_ touches: Set<NSTouch>) {
        var effective = 0
        var resting = 0
        var ended = 0
        for touch in touches {
            if touch.phase.contains(.ended) {
                ended += 1
            } else if touch.phase.contains(.stationary) {
                resting += 1
            } else {
                effective += 1
            }
        }
        append("raw=\(touches.count) eff=\(effective) resting=\(resting) ended=\(ended)")
    }

    static func select() {
        append("SELECT")
    }

    private static func append(_ line: String) {
        let entry = "\(timestampFormatter.string(from: Date())) \(line)\n"
        logQueue.async {
            guard let data = entry.data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: logURL) {
                try? handle.seekToEnd()
                handle.write(data)
                try? handle.close()
            } else {
                try? data.write(to: logURL, options: .atomic)
            }
        }
    }
}
