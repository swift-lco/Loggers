import Foundation
import IO
import Readers
import Writers

#if canImport(Compression)
import Compression
#endif

public extension StandardLogger {
    /// When a log file is closed and archived. The archive is `archive/` next to
    /// the log: `archive/<name>-<day>.log.gz` (`<name>-<day>.<n>.log.gz` when a
    /// day has several), compressed where the platform offers it, the newest
    /// `keep` per log kept.
    struct Rotation: Sendable, Hashable {
        /// Start a new file when the local day changes.
        public let daily: Bool

        /// Start a new file before one grows past this size.
        public let maximumBytes: Int?

        /// Archived files kept per log; older ones are removed.
        public let keep: Int

        public let compress: Bool
        public let timeZone: TimeZone

        public init(
            daily: Bool = true,
            maximumBytes: Int? = 64 * 1_024 * 1_024,
            keep: Int = 14,
            compress: Bool = true,
            timeZone: TimeZone = .current
        ) {
            self.daily = daily
            self.maximumBytes = maximumBytes.map { max(1, $0) }
            self.keep = max(1, keep)
            self.compress = compress
            self.timeZone = timeZone
        }

        /// Daily, at most 64 MiB per file, 14 archives kept, compressed.
        public static let standard = Self()

        /// `2026-12-01` in this rotation's time zone.
        func day(
            _ date: Date
        ) -> String {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone

            let parts = calendar.dateComponents(
                [.year, .month, .day],
                from: date
            )

            return String(
                format: "%04d-%02d-%02d",
                parts.year ?? 0,
                parts.month ?? 0,
                parts.day ?? 0
            )
        }
    }
}

/// Moving a closed log into `archive/`, compressing it, and keeping the newest.
enum LogArchive {
    /// `archive/<stem>-<day>.log`, or `.<n>.log` when that name (or its `.gz`) is taken.
    static func destination(
        for url: URL,
        day: String
    ) -> URL {
        let directory = url.deletingLastPathComponent()
            .appendingPathComponent("archive", isDirectory: true)
        let stem = url.deletingPathExtension().lastPathComponent

        var index = 0

        while true {
            let name = index == 0
                ? "\(stem)-\(day).log"
                : "\(stem)-\(day).\(index).log"
            let candidate = directory.appendingPathComponent(name)

            if !FileSystem.default.exists(candidate),
               !FileSystem.default.exists(candidate.appendingPathExtension("gz")) {
                return candidate
            }

            index += 1
        }
    }

    /// Compresses `archived` to `.gz` (when asked and possible), then keeps the
    /// newest `keep` archives of `stem`.
    static func finish(
        archived: URL,
        stem: String,
        rotation: StandardLogger.Rotation
    ) {
        if rotation.compress,
           let data = try? DataFileReader(archived).read().data,
           let compressed = Gzip.encode(data) {
            let target = archived.appendingPathExtension("gz")

            if (try? FileWriter(target).write(compressed, options: .overwriteWithoutBackup)) != nil {
                try? FileSystem.default.remove(archived)
            }
        }

        prune(
            directory: archived.deletingLastPathComponent(),
            stem: stem,
            keep: rotation.keep
        )
    }

    static func prune(
        directory: URL,
        stem: String,
        keep: Int
    ) {
        guard let entries = try? FileSystem.default.directory.contents(directory) else {
            return
        }

        let archives = entries
            .filter {
                let name = $0.lastPathComponent
                return name.hasPrefix("\(stem)-")
                    && (name.hasSuffix(".log") || name.hasSuffix(".log.gz"))
            }
            .sorted {
                $0.lastPathComponent < $1.lastPathComponent
            }

        guard archives.count > keep else {
            return
        }

        for old in archives.prefix(archives.count - keep) {
            try? FileSystem.default.remove(old)
        }
    }
}

/// gzip (RFC 1952) around a raw deflate stream, readable by `gzip -dc`.
enum Gzip {
    static func encode(
        _ data: Data
    ) -> Data? {
        #if canImport(Compression)
        guard !data.isEmpty else {
            return nil
        }

        let capacity = data.count + data.count / 10 + 1_024
        var deflated = Data(count: capacity)

        let written = deflated.withUnsafeMutableBytes { destination -> Int in
            data.withUnsafeBytes { source -> Int in
                guard let target = destination.bindMemory(to: UInt8.self).baseAddress,
                      let input = source.bindMemory(to: UInt8.self).baseAddress
                else {
                    return 0
                }

                return compression_encode_buffer(
                    target,
                    capacity,
                    input,
                    data.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }

        guard written > 0 else {
            return nil
        }

        deflated.count = written

        var output = Data([0x1F, 0x8B, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xFF])
        output.append(deflated)
        output.append(contentsOf: littleEndian(crc32(data)))
        output.append(contentsOf: littleEndian(UInt32(truncatingIfNeeded: data.count)))

        return output
        #else
        return nil
        #endif
    }

    private static func littleEndian(
        _ value: UInt32
    ) -> [UInt8] {
        [
            UInt8(value & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 24) & 0xFF),
        ]
    }

    private static let table: [UInt32] = (0..<256).map { index in
        var value = UInt32(index)

        for _ in 0..<8 {
            value = value & 1 == 1
                ? 0xEDB8_8320 ^ (value >> 1)
                : value >> 1
        }

        return value
    }

    static func crc32(
        _ data: Data
    ) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF

        for byte in data {
            crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }

        return crc ^ 0xFFFF_FFFF
    }
}
