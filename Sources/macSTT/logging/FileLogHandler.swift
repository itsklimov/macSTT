import Foundation
import Logging

/// Keeps the app's history in one file per month. The system log only remembers the last few days.
final class LogFile: @unchecked Sendable {
    static let shared = LogFile(
        directory: FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/macSTT", isDirectory: true)
    )

    private static let keptMonths = 6

    private let directory: URL
    // Writing to disk never makes a capture wait.
    private let queue = DispatchQueue(label: "com.wixfi.stt.log-file", qos: .utility)
    // Touched only on `queue`.
    private var openMonth = ""
    private var file: FileHandle?

    init(directory: URL) {
        self.directory = directory
    }

    func write(_ line: String, date: Date = Date()) {
        queue.async {
            let timestamp = date.formatted(Self.timestampStyle)
            let month = String(timestamp.prefix(7))
            if month != self.openMonth || self.file == nil {
                self.open(month: month, date: date)
            }
            try? self.file?.write(contentsOf: Data("\(timestamp) \(line)\n".utf8))
        }
    }

    func flush() {
        queue.sync {}
    }

    private func open(month: String, date: Date) {
        try? file?.close()
        file = nil
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent("macSTT-\(month).log")
            let descriptor = Darwin.open(url.path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            openMonth = month
            try deleteFiles(before: date)
        } catch {
            FileHandle.standardError.write(Data("Cannot keep the log in \(directory.path): \(error)\n".utf8))
        }
    }

    private func deleteFiles(before date: Date) throws {
        guard let oldestKept = Calendar.current.date(byAdding: .month, value: 1 - Self.keptMonths, to: date) else { return }
        let oldestName = "macSTT-\(oldestKept.formatted(Self.timestampStyle).prefix(7)).log"
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path)
        where name.wholeMatch(of: /macSTT-\d{4}-\d{2}\.log/) != nil && name < oldestName {
            try FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    private static let timestampStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .current)
}

struct FileLogHandler: LogHandler {
    let label: String
    var file = LogFile.shared
    var metadata: Logging.Logger.Metadata = [:]
    var logLevel: Logging.Logger.Level = .info

    subscript(metadataKey key: String) -> Logging.Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(event: Logging.LogEvent) {
        file.write("\(event.level) \(label.split(separator: ".").last ?? "app"): \(event.message)")
    }
}
