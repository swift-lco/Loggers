import Foundation
import Loggers
import Testing

private enum StandardLoggerTestingFailure: Error {
    case failed
}

@main
struct StandardLoggerTestingMain {
    static func main() async throws {
        let reporter = PlainTextTestReporter()
        let result = await TestRunner.run(
            StandardLoggerTestSuite.suite,
            sink: reporter
        )
        let rendered = await reporter.rendered()
        if !rendered.isEmpty {
            print(rendered)
        }
        if result.isFailure {
            throw StandardLoggerTestingFailure.failed
        }
    }
}

enum StandardLoggerTestSuite {
    static let suite = TestSuite(
        "standard-logger",
        title: "StandardLogger file writes"
    ) {
        Test("two writers on one file keep every line") {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("standard-logger-\(UUID().uuidString).log")
            defer { try? FileManager.default.removeItem(at: url) }

            // Two handles on one file, like two services sharing activity logs.
            let first = try StandardLogger(logFileURL: url)
            let second = try StandardLogger(logFileURL: url)

            for index in 0..<50 {
                await first.log("first \(index)")
                await second.log("second \(index)")
            }

            let lines = try String(contentsOf: url, encoding: .utf8)
                .split(separator: "\n")

            try Expect.equal(lines.count, 100, "logger.all-lines-kept")
            try Expect.equal(lines.filter { $0.hasSuffix("first 49") }.count, 1, "logger.first-writer-kept")
            try Expect.equal(lines.filter { $0.hasSuffix("second 49") }.count, 1, "logger.second-writer-kept")
            try Expect.true(lines.allSatisfy { $0.hasPrefix("[") }, "logger.no-torn-lines")
        }

        Test("an external truncate is followed, not padded") {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("standard-logger-\(UUID().uuidString).log")
            defer { try? FileManager.default.removeItem(at: url) }

            let logger = try StandardLogger(logFileURL: url)
            await logger.log("before rotation")

            // What a rotation job does: copy away, then truncate in place.
            try Data().write(to: url)
            await logger.log("after rotation")

            let text = try String(contentsOf: url, encoding: .utf8)
            try Expect.true(text.hasPrefix("["), "logger.no-null-padding")
            try Expect.equal(text.split(separator: "\n").count, 1, "logger.only-new-line")
        }

        Test("rotation by size archives gzip files and keeps the newest") {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("standard-logger-rotation-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: directory) }

            let url = directory.appendingPathComponent("activity-2xx.log")
            let logger = try StandardLogger(
                logFileURL: url,
                rotation: .init(daily: false, maximumBytes: 400, keep: 3)
            )

            for index in 0..<60 {
                await logger.log("request \(index) with some padding to fill the file faster")
            }

            // Compression and pruning run off the logger.
            try await Task.sleep(for: .milliseconds(500))

            let archive = directory.appendingPathComponent("archive", isDirectory: true)
            let names = try FileManager.default.contentsOfDirectory(atPath: archive.path).sorted()

            try Expect.equal(names.count, 3, "rotation.keeps-newest: \(names)")
            try Expect.true(names.allSatisfy { $0.hasPrefix("activity-2xx-") && $0.hasSuffix(".log.gz") }, "rotation.names: \(names)")

            for name in names {
                let check = Process()
                check.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
                check.arguments = ["-t", archive.appendingPathComponent(name).path]
                try check.run()
                check.waitUntilExit()
                try Expect.equal(check.terminationStatus, 0, "rotation.valid-gzip \(name)")
            }

            let current = try String(contentsOf: url, encoding: .utf8)
            try Expect.true(current.contains("request 59"), "rotation.current-has-latest")
            try Expect.true(current.utf8.count <= 400, "rotation.current-under-limit")
        }

        Test("a file from an earlier day is archived under that day at the first write") {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("standard-logger-day-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: directory) }

            let url = directory.appendingPathComponent("service.log")
            let first = try StandardLogger(logFileURL: url)
            await first.log("yesterday's line")

            let yesterday = Date().addingTimeInterval(-86_400)
            try FileManager.default.setAttributes([.modificationDate: yesterday], ofItemAtPath: url.path)

            let rotation = StandardLogger.Rotation(compress: false)
            let logger = try StandardLogger(logFileURL: url, rotation: rotation)
            await logger.log("today's line")

            try await Task.sleep(for: .milliseconds(300))

            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .current
            let parts = calendar.dateComponents([.year, .month, .day], from: yesterday)
            let day = String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)

            let archived = directory.appendingPathComponent("archive/service-\(day).log")
            let old = try String(contentsOf: archived, encoding: .utf8)
            let current = try String(contentsOf: url, encoding: .utf8)

            try Expect.true(old.contains("yesterday's line") && !old.contains("today's line"), "day.archived")
            try Expect.true(current.contains("today's line") && !current.contains("yesterday's line"), "day.current")
        }
    }
}
