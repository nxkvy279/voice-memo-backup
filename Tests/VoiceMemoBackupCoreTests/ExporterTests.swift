import Foundation
import SQLite3
@testable import VoiceMemoBackupCore

final class ExporterTests {
    private var scratch: URL?
    deinit { if let scratch { try? FileManager.default.removeItem(at: scratch) } }
    private func fixture() throws -> (URL, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        scratch = root
        let source = root.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let database = source.appendingPathComponent("CloudRecordings.db")
        let db = try Database(database, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        try db.query("""
            CREATE TABLE ZCLOUDRECORDING (Z_PK INTEGER PRIMARY KEY, ZUNIQUEID TEXT, ZENCRYPTEDTITLE TEXT,
            ZCUSTOMLABEL TEXT, ZPATH TEXT, ZDATE REAL, ZDURATION REAL, ZEVICTIONDATE REAL)
            """)
        let clips: [(String, String, String?, Double, Bool)] = [
            ("同名 錄音", "a.m4a", "first", 790_000_000.125, false),
            ("同名 錄音", "b.m4a", "second", 790_000_000.50, false),
            ("English：錄音", "c.qta", "layered", 790_000_001, false),
            ("2026/01/22: 測試", "d.m4a", "date", 790_000_002, false),
            ("待下載", "e.m4a", nil, 790_000_003, false),
            ("同名 錄音副本", "f.m4a", "first", 790_000_000.125, false),
            ("待移除", "g.m4a", "trash", 790_000_004, true),
        ]
        for (index, clip) in clips.enumerated() {
            try db.query("INSERT INTO ZCLOUDRECORDING VALUES (?,?,?,?,?,?,?,\(clip.4 ? "1" : "NULL"))",
                         [String(index + 1), "clip-\(index)", clip.0, "title-placeholder",
                          clip.1, String(clip.3), "1.25"])
            if let bytes = clip.2 { try Data(bytes.utf8).write(to: source.appendingPathComponent(clip.1)) }
        }
        return (database, root.appendingPathComponent("archive"))
    }

    func testBackupAndResumeSkip() throws {
        let (database, archive) = try fixture()
        var options = ExportOptions()
        options.skipCopies = true
        let first = try Exporter.run(database: database, output: archive, options: options)
        try expectEqual(first.copied, 3)
        try expectEqual(first.skipped, 2)
        try expectEqual(first.missing, 1)
        try expectEqual(first.issues, 1)
        let files = try FileManager.default.contentsOfDirectory(atPath: archive.appendingPathComponent("錄音").path)
        try expectEqual(Set(files), Set(["同名 錄音.m4a", "同名 錄音 1版.m4a", "English：錄音.qta"]))
        try expectEqual(try Data(contentsOf: archive.appendingPathComponent("錄音/English：錄音.qta")), Data("layered".utf8))
        let times = try files.filter { $0.hasPrefix("同名") }.map {
            try FileInfo(archive.appendingPathComponent("錄音/" + $0))
        }
        try expect(times.contains { $0.hasRecordingTime(1_768_307_200_125_000_000) })
        let repeated = try Exporter.run(database: database, output: archive, options: options)
        try expectEqual(repeated.existing, 3)
        try expectEqual(repeated.copied, 0)
    }

    func testTitleConversionAndExactDuplicate() throws {
        let (database, archive) = try fixture()
        var options = ExportOptions()
        options.translateFilename = true
        options.skipIdentical = true
        options.includeRecentlyDeleted = true
        let result = try Exporter.run(database: database, output: archive, options: options)
        try expectEqual(result.copied, 5)
        try expectEqual(result.identical, 1)
        try expectEqual(result.issues, 0)
        try expect(FileManager.default.fileExists(atPath: archive.appendingPathComponent("錄音/2026年1月22日- 測試.m4a").path))
        try expect(FileManager.default.fileExists(atPath: archive.appendingPathComponent("最近刪除/待移除.m4a").path))
        try expectEqual(convertedTitle("1/2: 03/09"), "1月2日- 3月9日")
        try expectEqual(convertedTitle("2025/2/29 abc/def"), "2025/2/29 abc/def")
    }

    func testSourceAndDestinationCannotOverlap() throws {
        let (database, _) = try fixture()
        let source = database.deletingLastPathComponent()
        var rejected = false
        do {
            _ = try Exporter.run(database: database, output: source.appendingPathComponent("archive"))
        } catch {
            rejected = true
        }
        try expect(rejected)
    }
}

private func expect(_ condition: Bool, line: Int = #line) throws {
    guard condition else { throw BackupError("Test failed at line \(line)") }
}

private func expectEqual<T: Equatable>(_ actual: T, _ expected: T, line: Int = #line) throws {
    guard actual == expected else {
        throw BackupError("Test failed at line \(line): \(actual) != \(expected)")
    }
}

@main
struct TestRunner {
    static func main() {
        do {
            try ExporterTests().testBackupAndResumeSkip()
            try ExporterTests().testTitleConversionAndExactDuplicate()
            try ExporterTests().testSourceAndDestinationCannotOverlap()
            print("Three export scenarios passed.")
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }
}
