import Foundation
import IO
import Writers

public actor StandardLogger {
    public var minimumLevel: LogLevel
    public var onError: ((Error) -> Void)?
    private var fileHandle: FileHandle?

    private var url: URL
    private let rotation: Rotation?

    /// The day the open file's lines belong to, and its size.
    private var day: String
    private var bytes: Int

    /// With `rotation`, the file is archived (see `Rotation`) when the day
    /// changes or it would grow past the size limit; without, it only grows.
    public init(
        logFileURL: URL,
        minimumLevel: LogLevel = .info,
        writeMode: StandardLoggerWriteMode = .append,
        rotation: Rotation? = nil
    ) throws {
        self.fileHandle = try Self.makeFileHandle(for: logFileURL, writeMode: writeMode)
        self.minimumLevel = minimumLevel
        self.url = logFileURL
        self.rotation = rotation

        // A file kept from an earlier day (a restart after midnight) still
        // belongs to that day, so the first write today archives it.
        let snapshot = try? FileInspector(logFileURL).inspect()
        let now = Date()
        self.bytes = snapshot?.byteCount ?? 0
        self.day = rotation?.day(
            (self.bytes > 0 ? snapshot?.modifiedAt : nil) ?? now
        ) ?? ""
    }
    
    deinit {
        try? fileHandle?.close()
    }
    
    public func configure(logFileURL: URL, writeMode: StandardLoggerWriteMode = .append) async throws {
        try fileHandle?.close()
        fileHandle = try Self.makeFileHandle(for: logFileURL, writeMode: writeMode)
        url = logFileURL
        bytes = (try? FileInspector(logFileURL).inspect().byteCount) ?? 0
        day = rotation?.day(Date()) ?? ""
    }
    
    public func log(_ message: String, level: LogLevel = .info) async {
        guard level >= minimumLevel else { return }

        let now  = Date()
        let ts   = Self.sharedFormatter.value.string(from: now)
        let line = "[\(ts)] [\(level.label)] \(message)\n"
        guard let data = line.data(using: String.Encoding.utf8) else {
            onError?(StandardLoggerError.failedToWriteLog("UTF-8 encoding failed"))
            return
        }

        rotateIfNeeded(
            adding: data.count,
            now: now
        )

        do {
            if let fh = fileHandle {
                try fh.write(contentsOf: data)
                bytes += data.count
            } else {
                FileHandle.standardOutput.write(data)
            }
        } catch {
            onError?(StandardLoggerError.failedToWriteLog(error.localizedDescription))
        }
    }
    
    public nonisolated func info(_  message: String) { Task { await log(message, level: .info)  } }
    public nonisolated func warn(_  message: String) { Task { await log(message, level: .warn)  } }
    public nonisolated func error(_ message: String) { Task { await log(message, level: .error) } }
    public nonisolated func critical(_ message: String) { Task { await log(message, level: .critical) } }
    public nonisolated func debug(_ message: String) { Task { await log(message, level: .debug) } }

    // private static let sharedFormatter: ISO8601DateFormatter = {
    //     let f = ISO8601DateFormatter()
    //     f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    //     return f
    // }()

    private static let sharedFormatter = FormatterBox {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }

    private struct FormatterBox<T>: @unchecked Sendable {
        let value: T
        init(_ make: () -> T) { self.value = make() }
    }

    private static func makeFileHandle(
        for url: URL,
        writeMode: StandardLoggerWriteMode
    ) throws -> FileHandle? {
        // guard let url = url else { return nil }
        let dir = url.deletingLastPathComponent()
        let fm = FileManager.default
        try fm.createDirectory(
            at: dir, withIntermediateDirectories: true
        )

        // let created = FileManager.default.createFile(atPath: url.path, contents: nil)
        // guard created || FileManager.default.fileExists(atPath: url.path) else {
        //     throw StandardLoggerError.failedToCreateLogFile(url.path)
        // }

        switch writeMode {
        case .append:
            // Only create the file if missing; do not truncate or touch contents.
            if !fm.fileExists(atPath: url.path) {
                let created = fm.createFile(atPath: url.path, contents: nil)
                guard created else {
                    throw StandardLoggerError.failedToCreateLogFile(url.path)
                }
            }

        case .reset(let options):
            let safe = SafeFile(url)
            _ = try safe.write(Data(), options: options)
        }

        // O_APPEND: every write lands at the current end of the file. Several
        // processes share one log (server/activity-*.log); with a seek-once
        // handle each wrote at its own stale offset and overwrote the others.
        // It also lets an external job truncate the file to rotate it.
        let descriptor = open(url.path, O_WRONLY | O_APPEND)
        guard descriptor >= 0 else {
            throw StandardLoggerError.failedToOpenLogFile(url.path)
        }

        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    /// Archives the open file when the day changed or `adding` bytes would pass
    /// the size limit, then continues in a fresh file at the same path.
    /// Compression and pruning run off the logger.
    private func rotateIfNeeded(
        adding count: Int,
        now: Date
    ) {
        guard let rotation, fileHandle != nil else {
            return
        }

        let today = rotation.day(now)
        let newDay = rotation.daily && today != day
        let tooLarge = rotation.maximumBytes.map { bytes > 0 && bytes + count > $0 } ?? false

        guard newDay || tooLarge else {
            return
        }

        guard bytes > 0 else {
            day = today
            return
        }

        do {
            try fileHandle?.close()
            fileHandle = nil

            let archived = LogArchive.destination(
                for: url,
                day: day
            )

            try FileSystem.default.directory.create(
                archived.deletingLastPathComponent()
            )
            try FileSystem.default.move(
                url,
                to: archived
            )

            fileHandle = try Self.makeFileHandle(
                for: url,
                writeMode: .append
            )
            bytes = 0
            day = today

            let stem = url.deletingPathExtension().lastPathComponent

            Task.detached(priority: .utility) {
                LogArchive.finish(
                    archived: archived,
                    stem: stem,
                    rotation: rotation
                )
            }
        } catch {
            onError?(StandardLoggerError.failedToWriteLog("rotation failed: \(error.localizedDescription)"))

            if fileHandle == nil {
                fileHandle = try? Self.makeFileHandle(
                    for: url,
                    writeMode: .append
                )
            }
        }
    }

    public func setLevel(to level: LogLevel) {
        self.minimumLevel = level
    }
}
