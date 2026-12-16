import Foundation

/// Diagnostics for the PC: every log line goes to a local file (about 2 MB, one older file kept) and, in
/// batches, over the existing connection to the PC. It never wakes the glasses and never opens audio:
/// lines wait here until the connection is up anyway.
final class DiagLog: @unchecked Sendable {
    static let shared = DiagLog()

    /// Sends one batch to the PC. Returns false if it could not be sent now (the lines are kept).
    var sender: (@MainActor ([String]) async -> Bool)?

    private let lock = NSLock()
    private var pending: [String] = []
    private var lastSentAt = Date()
    private var sending = false
    private var fileBytes = -1
    private let fileQueue = DispatchQueue(label: "rayban.diag.file", qos: .utility)

    private let batchLines = 50
    private let batchInterval: TimeInterval = 300
    private let retryInterval: TimeInterval = 60
    private let maxPending = 3000
    private let maxBatch = 200
    private let maxFileBytes = 2_000_000
    private static let urgentWords = ["fail", "error", "refused", "not available", "unavailable", "lost"]

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    private init() {}

    func log(_ line: String) {
        let stamped = "\(Self.stamp.string(from: Date()))  \(line)"
        let lowered = line.lowercased()
        let urgent = Self.urgentWords.contains { lowered.contains($0) }
        let due = add(stamped, urgent: urgent)
        fileQueue.async { [weak self] in self?.append(stamped) }
        if due { flushSoon() }
    }

    /// Send what is waiting (called when the connection comes up and with the 10-minute snapshot)
    func flushSoon() {
        Task { @MainActor [weak self] in await self?.flush() }
    }

    private func add(_ line: String, urgent: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        pending.append(line)
        if pending.count > maxPending { pending.removeFirst(pending.count - maxPending) }
        return urgent || pending.count >= batchLines || Date().timeIntervalSince(lastSentAt) >= batchInterval
    }

    private func takeBatch() -> [String]? {
        lock.lock()
        defer { lock.unlock() }
        guard !sending, !pending.isEmpty else { return nil }
        sending = true
        return Array(pending.prefix(maxBatch))
    }

    /// - Returns: true if more lines are waiting
    private func finish(_ batch: [String], sent: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        sending = false
        if sent {
            // Lines can have been dropped at the front in the meantime (cap) – remove only what is still there
            if let last = batch.last, let index = pending.firstIndex(of: last) {
                pending.removeFirst(index + 1)
            }
            lastSentAt = Date()
            return pending.count >= batchLines
        }
        // Not connected: try again in about a minute (with the next log line), not with every line
        lastSentAt = Date().addingTimeInterval(retryInterval - batchInterval)
        return false
    }

    @MainActor
    private func flush() async {
        guard let sender else { return }
        while let batch = takeBatch() {
            let sent = await sender(batch)
            if !finish(batch, sent: sent) { break }
        }
    }

    // MARK: Local file

    private var fileURL: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("diag.log")
    }

    private func append(_ line: String) {
        guard let url = fileURL else { return }
        let data = Data((line + "\n").utf8)
        if fileBytes < 0 {
            fileBytes = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0
        }
        if fileBytes + data.count > maxFileBytes {
            let older = url.deletingLastPathComponent().appendingPathComponent("diag.1.log")
            try? FileManager.default.removeItem(at: older)
            try? FileManager.default.moveItem(at: url, to: older)
            fileBytes = 0
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
        fileBytes += data.count
    }
}
