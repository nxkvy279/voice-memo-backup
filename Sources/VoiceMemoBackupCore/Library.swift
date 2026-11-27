import Darwin
import Foundation
import IOKit
import SQLite3

public struct BackupError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

final class Database {
    private var handle: OpaquePointer?
    init(_ url: URL, flags: Int32) throws {
        let result = sqlite3_open_v2(url.path, &handle, flags, nil)
        guard result == SQLITE_OK else {
            let error = BackupError(handle.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite 無法開啟")
            sqlite3_close(handle)
            handle = nil
            throw error
        }
        sqlite3_busy_timeout(handle, 3_000)
    }

    deinit { sqlite3_close(handle) }

    func query(_ sql: String, _ values: [String] = [], row: (OpaquePointer) throws -> Void = { _ in }) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw failure()
        }
        defer { sqlite3_finalize(statement) }
        for (index, value) in values.enumerated() {
            let bound = value.utf8CString.withUnsafeBufferPointer { bytes in
                sqlite3_bind_text(statement, Int32(index + 1), bytes.baseAddress, Int32(bytes.count - 1), sqliteTransient)
            }
            guard bound == SQLITE_OK else { throw failure() }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return
            case SQLITE_ROW: try row(statement)
            default: throw failure()
            }
        }
    }

    private func failure() -> BackupError { BackupError(String(cString: sqlite3_errmsg(handle))) }
}

func sqlText(_ s: OpaquePointer, _ index: Int32) -> String? {
    guard sqlite3_column_type(s, index) == SQLITE_TEXT, let ptr = sqlite3_column_text(s, index) else { return nil }
    let count = Int(sqlite3_column_bytes(s, index))
    return String(decoding: UnsafeBufferPointer(start: ptr, count: count), as: UTF8.self)
}

func posix(_ url: URL, _ code: Int32 = errno) -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: url.path])
}

struct FileInfo: Equatable {
    let value: stat
    init(_ url: URL) throws {
        var result = stat()
        guard lstat(url.path, &result) == 0 else { throw posix(url) }
        guard result.st_mode & S_IFMT == S_IFREG, result.st_size > 0 else {
            throw BackupError("找不到可讀的完整音訊")
        }
        guard result.st_flags & UInt32(bitPattern: SF_DATALESS) == 0 else { throw BackupError("音訊仍需下載") }
        value = result
    }

    var bytes: Int64 { value.st_size }
    var stamp: String {
        let values: [Int64] = [
            Int64(value.st_dev), Int64(bitPattern: value.st_ino), bytes,
            Int64(value.st_mtimespec.tv_sec), Int64(value.st_mtimespec.tv_nsec),
            Int64(value.st_ctimespec.tv_sec), Int64(value.st_ctimespec.tv_nsec)
        ]
        return values.map { String($0) }.joined(separator: ":")
    }

    static func == (left: Self, right: Self) -> Bool { left.stamp == right.stamp }

    func hasRecordingTime(_ nanoseconds: Int64) -> Bool {
        func valueInNanoseconds(_ time: timespec) -> Int64 {
            Int64(time.tv_sec) * 1_000_000_000 + Int64(time.tv_nsec)
        }
        return valueInNanoseconds(value.st_birthtimespec) == nanoseconds
            && valueInNanoseconds(value.st_mtimespec) == nanoseconds
    }
}

public enum SourceLibrary {
    private static let dbNames = ["CloudRecordings.db", "Recordings.db"]

    public static func database(in folder: URL) -> URL? {
        dbNames.map { folder.appendingPathComponent($0) }.first {
            FileManager.default.fileExists(atPath: $0.path)
        }
    }

    public static func localDatabase(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL? {
        [
            "Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings",
            "Library/Application Support/com.apple.voicememos/Recordings"
        ].lazy.compactMap { database(in: home.appendingPathComponent($0)) }.first
    }
}

public enum USBDevices {
    public static func names() -> [String] {
        guard let match = IOServiceMatching("IOUSBHostDevice") else { return [] }
        var iterator = io_iterator_t()
        guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var names = Set<String>()
        while case let device = IOIteratorNext(iterator), device != 0 {
            defer { IOObjectRelease(device) }
            func value(_ key: String) -> Any? {
                IORegistryEntryCreateCFProperty(device, key as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue()
            }
            if (value("idVendor") as? NSNumber)?.intValue == 0x05ac,
               let product = value("USB Product Name") as? String,
               product.hasPrefix("iPhone") || product.hasPrefix("iPad") {
                names.insert(product)
            }
        }
        return names.sorted()
    }
}

struct Recording {
    let id: String
    let title: String
    let source: URL?
    let originalPath: String
    let nanoseconds: Int64?
    let duration: Double?
    let recentlyDeleted: Bool
}

func readLibrary(_ url: URL) throws -> [Recording] {
    let db = try Database(url, flags: SQLITE_OPEN_READONLY)
    try db.query("PRAGMA query_only = ON")
    try db.query("BEGIN")
    var tables = Set<String>()
    try db.query("SELECT name FROM sqlite_master WHERE type = 'table'") { s in
        if let name = sqlText(s, 0) { tables.insert(name) }
    }
    let candidates = ["ZCLOUDRECORDING", "ZRECORDING"].filter { tables.contains($0) }
    guard !candidates.isEmpty else { throw BackupError("這個資料庫沒有可辨識的語音備忘錄記錄") }

    let root = url.deletingLastPathComponent().resolvingSymlinksInPath()
    var records = [Recording]()
    var seen = Set<String>()
    for table in candidates {
        var columns = Set<String>()
        try db.query("PRAGMA table_info(\(table))") { s in
            if let name = sqlText(s, 1) { columns.insert(name) }
        }
        guard columns.isSuperset(of: ["Z_PK", "ZPATH", "ZDATE", "ZCUSTOMLABEL"]) else {
            throw BackupError("此版本的語音備忘錄資料庫格式目前無法辨識")
        }
        let fields = ["Z_PK", "ZUNIQUEID", "ZENCRYPTEDTITLE", "ZCUSTOMLABELFORSORTING",
                      "ZCUSTOMLABEL", "ZPATH", "ZDATE", "ZDURATION", "ZEVICTIONDATE"]
        let list = fields.map { columns.contains($0) ? $0 : "NULL" }.joined(separator: ", ")
        try db.query("SELECT \(list) FROM \(table) ORDER BY ZDATE DESC, Z_PK") { s in
            let id = sqlText(s, 1) ?? "\(table)-\(sqlite3_column_int64(s, 0))"
            guard seen.insert(id).inserted else { return }
            let modern = sqlite3_column_type(s, 2) != SQLITE_NULL
            let title = (modern ? sqlText(s, 2) ?? sqlText(s, 3) : sqlText(s, 3) ?? sqlText(s, 4)) ?? ""
            let rawPath = sqlText(s, 5) ?? ""
            let date = sqlite3_column_double(s, 6)
            let nanoseconds: Int64?
            if sqlite3_column_type(s, 6) != SQLITE_NULL, date.isFinite, abs(date) < 4e9 {
                let seconds = date.rounded(.down)
                let fraction = Int64(((date - seconds) * 1e9).rounded())
                nanoseconds = (Int64(seconds) + 978_307_200) * 1_000_000_000 + fraction
            } else {
                nanoseconds = nil
            }
            let duration = sqlite3_column_type(s, 7) != SQLITE_NULL ? sqlite3_column_double(s, 7) : nil
            records.append(Recording(id: id, title: title, source: resolvedAudio(rawPath, under: root),
                                     originalPath: rawPath, nanoseconds: nanoseconds, duration: duration,
                                     recentlyDeleted: sqlite3_column_type(s, 8) != SQLITE_NULL))
        }
    }
    try db.query("COMMIT")
    return records
}

private func resolvedAudio(_ rawPath: String, under root: URL) -> URL? {
    guard !rawPath.isEmpty, !rawPath.contains("\0") else { return nil }
    let path: String
    if rawPath.hasPrefix("file:") {
        guard let url = URL(string: rawPath), url.isFileURL, ["", "localhost"].contains(url.host ?? "") else { return nil }
        path = url.path
    } else {
        path = rawPath
    }
    guard !path.split(separator: "/").contains("..") else { return nil }
    let name = (path as NSString).lastPathComponent
    let ext = (name as NSString).pathExtension.lowercased()
    guard ["m4a", "qta", "wav", "caf", "aac", "aif", "aiff"].contains(ext) else { return nil }
    let audio = root.appendingPathComponent(path.hasPrefix("/") ? name : path)
    guard audio.deletingLastPathComponent().resolvingSymlinksInPath().path == audio.deletingLastPathComponent().path,
          audio.standardizedFileURL.path.hasPrefix(root.path + "/") else { return nil }
    return audio
}
