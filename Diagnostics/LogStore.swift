import Foundation
import os

enum LogLevel: String, Sendable {
    case notice = "INFO", warning = "WARN", error = "ERROR", crash = "CRASH"
}

struct LogEntry: Sendable, Equatable {
    let level: LogLevel
    let text: String

    init(_ level: LogLevel, _ message: String, date: Date = Date()) {
        self.level = level
        let timestamp = date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        let body = level == .crash ? message : message.components(separatedBy: .newlines).joined(separator: " ")
        text = "\(timestamp) [\(level.rawValue)] \(body)"
    }

    init?(line: String) {
        guard let tag = line.split(separator: " ", maxSplits: 2).dropFirst().first,
              let level = LogLevel(rawValue: String(tag.dropFirst().dropLast())) else { return nil }
        self.level = level
        text = line
    }
}

struct LogRing {
    private var entries: [LogEntry] = []
    private var head = 0
    let capacity: Int

    init(capacity: Int) { self.capacity = max(1, capacity) }

    mutating func append(_ entry: LogEntry) {
        if entries.count < capacity { entries.append(entry) }
        else {
            entries[head] = entry
            head = (head + 1) % capacity
        }
    }

    var ordered: [LogEntry] { Array(entries[head...] + entries[..<head]) }
}

/// App events go through this single sink. The lock serializes ring and file
/// updates across the UI, session, video and export queues. Fatal handlers never
/// take this lock. Synchronous appends keep the last pre-call entry on disk.
final class LogStore: @unchecked Sendable {
    static let shared = LogStore(directory: URL.applicationSupportDirectory
        .appending(path: "LumenRaw/logs", directoryHint: .isDirectory))
    private let logger = Logger(subsystem: "com.lumenraw.app", category: "LumenRaw")
    private let lock = NSLock()
    private let directory: URL
    private let limit: Int
    private let active: URL
    private let previous: URL
    let pendingCrash: URL
    private var ring: LogRing
    private var reports: [LogEntry] = []
    private var unseen = false
    private var stream: FileHandle?
    private var diagnosticLog: FileHandle?
    private let background = DispatchQueue(label: "com.lumenraw.log", qos: .utility)

    func beginDiagnosticLog(_ url: URL) throws {
        try lock.withLock {
            try Data().write(to: url)
            diagnosticLog = try FileHandle(forWritingTo: url)
        }
    }

    func endDiagnosticLog() throws {
        background.sync {}
        try lock.withLock {
            defer { diagnosticLog = nil }
            try diagnosticLog?.close()
        }
    }
    private var length = 0
    private var revision = 0

    init(directory: URL, capacity: Int = 1000, limit: Int = 256 * 1024) {
        self.directory = directory
        self.limit = limit
        ring = LogRing(capacity: capacity)
        active = directory.appendingPathComponent("events.log")
        previous = directory.appendingPathComponent("events.previous.log")
        pendingCrash = directory.appendingPathComponent("pending.crash")
        let files = FileManager.default
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            for file in [previous, active] where files.fileExists(atPath: file.path) {
                let data = try Data(contentsOf: file)
                if file == active { length = data.count }
                for line in String(decoding: data, as: UTF8.self).split(separator: "\n").suffix(capacity) {
                    if let entry = LogEntry(line: String(line)) { ring.append(entry) }
                }
            }
            if files.fileExists(atPath: pendingCrash.path),
               (try pendingCrash.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > 0 {
                unseen = true
                let archive = directory.appendingPathComponent("\(UUID().uuidString).crash")
                try files.moveItem(at: pendingCrash, to: archive)
            }
            let archives = try crashFiles().map { url in
                (url, try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? Date())
            }.sorted { $0.1 > $1.1 }
            for (index, archive) in archives.enumerated() {
                if index >= 5 { try files.removeItem(at: archive.0); continue }
                let report = String(decoding: try Data(contentsOf: archive.0), as: UTF8.self)
                reports.append(LogEntry(.crash, report, date: archive.1))
            }
        } catch {
            let failure = LogEntry(.error, "Log recovery failed | \(error.localizedDescription)")
            logger.error("\(failure.text, privacy: .private)")
            ring.append(failure)
        }
    }

    private func crashFiles() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "crash" && $0.lastPathComponent != pendingCrash.lastPathComponent }
    }

    var hasUnreadCrash: Bool { lock.withLock { unseen } }
    func acknowledge() { lock.withLock { unseen = false } }

    func snapshot(after version: Int = -1) -> (revision: Int, entries: [LogEntry])? {
        lock.withLock {
            guard version != revision else { return nil }
            return (revision, reports + ring.ordered.reversed())
        }
    }

    func notice(_ message: String) { record(LogEntry(.notice, message)) }
    func warning(_ message: String) { record(LogEntry(.warning, message)) }
    func error(_ message: String) { record(LogEntry(.error, message)) }

    private func record(_ entry: LogEntry) {
        if Thread.isMainThread && self === Self.shared {
            background.async { [self] in append(entry) }
        } else { append(entry) }
    }

    private func append(_ entry: LogEntry) {
        switch entry.level {
        case .notice: logger.notice("\(entry.text, privacy: .private)")
        case .warning: logger.warning("\(entry.text, privacy: .private)")
        case .error, .crash: logger.error("\(entry.text, privacy: .private)")
        }
        lock.withLock {
            revision += 1
            ring.append(entry)
            do {
                let data = Data((entry.text + "\n").utf8)
                try diagnosticLog?.write(contentsOf: data)
                let files = FileManager.default
                if length > 0 && length + data.count > limit {
                    try stream?.close()
                    stream = nil
                    if files.fileExists(atPath: previous.path) { try files.removeItem(at: previous) }
                    try files.moveItem(at: active, to: previous)
                    length = 0
                }
                if stream == nil {
                    if !files.fileExists(atPath: active.path) { try Data().write(to: active) }
                    let handle = try FileHandle(forWritingTo: active)
                    length = Int(try handle.seekToEnd())
                    stream = handle
                }
                try stream?.write(contentsOf: data)
                length += data.count
            } catch {
                stream = nil
                ring.append(LogEntry(.error, "Log write failed | \(error.localizedDescription)"))
            }
        }
    }

    func clear() throws {
        try lock.withLock {
            try stream?.close()
            stream = nil
            let files = FileManager.default
            for file in try crashFiles() + [active, previous] where files.fileExists(atPath: file.path) {
                try files.removeItem(at: file)
            }
            // Leave the empty, pre-opened crash descriptor in place.
            length = 0
            ring = LogRing(capacity: ring.capacity)
            reports.removeAll()
            unseen = false
            revision += 1
        }
    }
}
