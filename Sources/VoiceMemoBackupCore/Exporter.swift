import CryptoKit
import Darwin
import Foundation
import SQLite3

public struct ExportOptions: Sendable {
    public var translateFilename = false
    public var skipCopies = false
    public var skipIdentical = false
    public var includeRecentlyDeleted = false
    public init() {}
}

public struct ExportProgress: Sendable {
    public let total: Int
    public let processed: Int
    public let totalBytes: Int64
    public let processedBytes: Int64
    public let availableBytes: Int64
    public let bytesPerSecond: Double
    public let secondsRemaining: Double?
    public let current: String

    public var fraction: Double {
        totalBytes > 0 ? Double(processedBytes) / Double(totalBytes) : (total > 0 ? Double(processed) / Double(total) : 0)
    }
}

public struct ExportResult: Sendable {
    public let copied: Int
    public let existing: Int
    public let identical: Int
    public let skipped: Int
    public let missing: Int
    public let issues: Int
    public let report: URL
}

enum Outcome: String {
    case copied = "已匯出"
    case existing = "已完成"
    case identical = "內容重複，沿用既有檔案"
    case skipped = "依設定略過"
    case missing = "缺少本機音訊"
    case issue = "例外"
    case pending = "待匯出"
}

struct ReportRow {
    let recording: Recording
    var filename: String
    var bytes: Int64?
    var relativePath = ""
    var digest = ""
    var outcome = Outcome.pending
    var detail = ""
}

private struct TaskEntry {
    let index: Int
    let source: URL
    let info: FileInfo
    let date: Int64
    let key: String
}

private struct IndexEntry {
    let path: String
    var digest: String
    var stamp: String
    let date: Int64
    let bytes: Int64

    var contentKey: String { "\(bytes):\(date):\(digest)" }
}

private final class Index {
    let db: Database
    var entries = [String: IndexEntry]()
    var matching = [String: IndexEntry]()
    var reserved = Set<String>()

    init(_ url: URL) throws {
        db = try Database(url, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        try db.query("CREATE TABLE IF NOT EXISTS exports (id TEXT PRIMARY KEY, path TEXT NOT NULL, digest TEXT NOT NULL, stamp TEXT NOT NULL, date INTEGER NOT NULL, bytes INTEGER NOT NULL)")
        try db.query("SELECT id, path, digest, stamp, date, bytes FROM exports") { s in
            guard let id = sqlText(s, 0), let path = sqlText(s, 1) else { return }
            let entry = IndexEntry(path: path, digest: sqlText(s, 2) ?? "", stamp: sqlText(s, 3) ?? "",
                                   date: sqlite3_column_int64(s, 4), bytes: sqlite3_column_int64(s, 5))
            entries[id] = entry
            reserved.insert(normalized(path))
            if !entry.digest.isEmpty { matching[entry.contentKey] = entry }
        }
    }

    func save(_ entry: IndexEntry, key: String) throws {
        try db.query("INSERT OR REPLACE INTO exports VALUES (?, ?, ?, ?, ?, ?)",
                     [key, entry.path, entry.digest, entry.stamp, String(entry.date), String(entry.bytes)])
        entries[key] = entry
        reserved.insert(normalized(entry.path))
        if !entry.digest.isEmpty { matching[entry.contentKey] = entry }
    }
}

private let fileManager = FileManager.default
private let chunk = 4 * 1024 * 1024
private let diskReserve = Int64(128 * 1024 * 1024)
private let slashDates = try! NSRegularExpression(
    pattern: "(?<![0-9/])(?:(\\d{4})/)?([0-9]{1,2})/([0-9]{1,2})(?![0-9/])"
)

func convertedTitle(_ title: String) -> String {
    var result = title[...]
    let source = title as NSString
    for match in slashDates.matches(in: title, range: NSRange(location: 0, length: source.length)).reversed() {
        guard let range = Range(match.range, in: title),
              let month = Int(source.substring(with: match.range(at: 2))),
              let day = Int(source.substring(with: match.range(at: 3))) else { continue }
        let yearRange = match.range(at: 1)
        let year = yearRange.location == NSNotFound ? nil : source.substring(with: yearRange)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let components = DateComponents(year: Int(year ?? "2000"), month: month, day: day)
        guard components.isValidDate(in: calendar) else { continue }
        result.replaceSubrange(range, with: (year.map { "\($0)年" } ?? "") + "\(month)月\(day)日")
    }
    return result.replacingOccurrences(of: ":", with: "-")
}

private func normalized(_ name: String) -> String {
    name.decomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
}

private func entryURL(_ path: String, under root: URL) throws -> URL {
    let parts = path.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count == 2, ["錄音", "最近刪除"].contains(String(parts[0])),
          !parts[1].isEmpty, ![".", ".."].contains(String(parts[1])) else {
        throw BackupError("備份索引含有不合法的匯出路徑")
    }
    let url = root.appendingPathComponent(path)
    guard url.resolvingSymlinksInPath().path == url.path else {
        throw BackupError("備份路徑含有符號連結")
    }
    return url
}

private func filenameIssue(_ name: String, title: String, limit: Int) -> String? {
    if title.isEmpty { return "資料庫沒有可確認的錄音標題" }
    if ["/", ":", "\0"].contains(where: { name.contains($0) }) {
        return "原標題含有無法原樣儲存的字元"
    }
    if name.utf8.count > limit { return "檔名超過目的地的長度限制" }
    return nil
}

private func choosePath(_ filename: String, category: String, root: URL, index: Index, limit: Int) throws -> String {
    let stem = (filename as NSString).deletingPathExtension
    let ext = (filename as NSString).pathExtension
    for number in 0..<10_000 {
        let name = number == 0 ? filename : "\(stem) \(number)版.\(ext)"
        guard name.utf8.count <= limit else { throw BackupError("加上版本編號後檔名太長") }
        let path = category + "/" + name
        if !index.reserved.contains(normalized(path)), !fileExists(root.appendingPathComponent(path)) { return path }
    }
    throw BackupError("找不到可用的版本編號")
}

private func fileExists(_ url: URL) -> Bool {
    var info = stat()
    return lstat(url.path, &info) == 0
}

private func ensureDirectory(_ url: URL) throws {
    guard url.resolvingSymlinksInPath().path == url.path else { throw BackupError("備份資料夾含有符號連結") }
    try fileManager.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
}

private func freeBytes(_ url: URL) -> Int64 {
    let attributes = try? fileManager.attributesOfFileSystem(forPath: url.path)
    return (attributes?[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
}

private func digest<T: Sequence>(_ value: T) -> String where T.Element == UInt8 {
    value.map { String(format: "%02x", $0) }.joined()
}

private func fileHash(_ url: URL) throws -> String {
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    var sha = SHA256()
    while let buffer = try file.read(upToCount: chunk), !buffer.isEmpty {
        try Task.checkCancellation()
        sha.update(data: buffer)
    }
    return digest(sha.finalize())
}

private func setRecordingTime(_ url: URL, _ time: Int64) throws {
    let sec = Int(time / 1_000_000_000)
    let ns = Int(time % 1_000_000_000)
    var date = timespec(tv_sec: ns < 0 ? sec - 1 : sec, tv_nsec: ns < 0 ? ns + 1_000_000_000 : ns)
    let times = [date, date]
    guard times.withUnsafeBufferPointer({ utimensat(AT_FDCWD, url.path, $0.baseAddress, AT_SYMLINK_NOFOLLOW) }) == 0 else {
        throw posix(url)
    }
    var attributes = attrlist()
    attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
    attributes.commonattr = attrgroup_t(ATTR_CMN_CRTIME)
    guard setattrlist(url.path, &attributes, &date, MemoryLayout<timespec>.stride, UInt32(FSOPT_NOFOLLOW)) == 0 else {
        throw posix(url)
    }
    guard try FileInfo(url).hasRecordingTime(time) else { throw BackupError("目的地無法精確保留錄音的建立及修改時間") }
}

private func copyPartial(_ source: URL, _ temp: URL, info: FileInfo) throws {
    if !fileExists(temp) {
        guard fileManager.createFile(atPath: temp.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw BackupError("無法建立暫存檔")
        }
    }
    var part = stat()
    guard lstat(temp.path, &part) == 0, part.st_mode & S_IFMT == S_IFREG else {
        throw BackupError("暫存路徑指向非一般檔案")
    }
    let output = try FileHandle(forWritingTo: temp)
    defer { try? output.close() }
    let input = try FileHandle(forReadingFrom: source)
    defer { try? input.close() }
    let offset = part.st_size > info.bytes ? 0 : part.st_size
    guard freeBytes(temp.deletingLastPathComponent()) >= info.bytes - offset + diskReserve else {
        throw BackupError("目的地可用空間不足")
    }
    if offset == 0 { try output.truncate(atOffset: 0) }
    try input.seek(toOffset: UInt64(offset))
    try output.seek(toOffset: UInt64(offset))
    while let data = try input.read(upToCount: chunk), !data.isEmpty {
        try Task.checkCancellation()
        try output.write(contentsOf: data)
    }
    try output.synchronize()
}

private func verifiedSource(_ task: TaskEntry) throws -> String {
    guard try FileInfo(task.source) == task.info else { throw BackupError("錄音在匯出期間有變動，請重試") }
    let hash = try fileHash(task.source)
    guard try FileInfo(task.source) == task.info else { throw BackupError("錄音在校驗期間有變動，請重試") }
    return hash
}

private func transfer(_ task: TaskEntry, target: URL, temp: URL, expectedHash: String?) throws -> (String, Outcome) {
    if fileExists(target) {
        let before = try FileInfo(target)
        let hash = try expectedHash ?? verifiedSource(task)
        guard before.bytes == task.info.bytes, try fileHash(target) == hash,
              before.hasRecordingTime(task.date), try FileInfo(target) == before else {
            throw BackupError("已有同名檔案，內容或日期和來源不同")
        }
        return (hash, .existing)
    }

    for attempt in 0..<3 {
        try Task.checkCancellation()
        do {
            if !fileExists(temp), clonefile(task.source.path, temp.path, UInt32(CLONE_NOFOLLOW | CLONE_NOOWNERCOPY)) == 0 {
                // APFS clone already has the original bytes.
            } else if !(fileExists(temp) && (try? FileInfo(temp).bytes) == task.info.bytes) {
                try copyPartial(task.source, temp, info: task.info)
            }
            let part = try FileInfo(temp)
            let hash = try expectedHash ?? verifiedSource(task)
            let partHash = try fileHash(temp)
            if part.bytes != task.info.bytes || partHash != hash {
                try fileManager.removeItem(at: temp)
                throw BackupError("來源和備份的 SHA-256 不一致")
            }
            guard try FileInfo(task.source) == task.info else { throw BackupError("錄音在匯出期間有變動，請重試") }
            guard chmod(temp.path, 0o600) == 0 else { throw posix(temp) }
            try setRecordingTime(temp, task.date)
            guard renamex_np(temp.path, target.path, UInt32(RENAME_EXCL)) == 0 else { throw posix(target) }
            return (hash, .copied)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            if attempt == 2 || fileExists(target) { throw error }
            Thread.sleep(forTimeInterval: 0.2 * Double(attempt + 1))
        }
    }
    throw BackupError("錄音匯出失敗")
}

private func csv(_ text: String) -> String {
    // Prevent spreadsheet apps from interpreting a recording title as a formula.
    let first = text.drop(while: { $0 == " " }).first
    let value = first.map { "=+-@\t\r".contains($0) } == true ? "'" + text : text
    return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
}

private func report(_ rows: [ReportRow], root: URL) throws -> URL {
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let header = ["原標題", "原始錄音日期 UTC", "Unix 奈秒", "長度（秒）", "容量（位元組）", "來源檔案",
                  "匯出相對路徑", "狀態", "SHA-256", "說明"].map(csv).joined(separator: ",")
    func line(_ row: ReportRow) -> String {
        let time = row.recording.nanoseconds
        let date = time.map { iso.string(from: Date(timeIntervalSince1970: Double($0) / 1e9)) } ?? ""
        return [row.recording.title, date, time.map { String($0) } ?? "",
                row.recording.duration.map { String($0) } ?? "", row.bytes.map { String($0) } ?? "",
                row.recording.source?.path ?? row.recording.originalPath, row.relativePath,
                row.outcome.rawValue, row.digest, row.detail].map(csv).joined(separator: ",")
    }
    let report = root.appendingPathComponent("匯出紀錄.csv")
    for (url, selected) in [(report, rows),
                            (root.appendingPathComponent("例外報告.csv"), rows.filter { [.missing, .issue, .pending].contains($0.outcome) })] {
        if fileExists(url), url.resolvingSymlinksInPath().path != url.path {
            throw BackupError("報告路徑指向符號連結")
        }
        try ("\u{FEFF}" + ([header] + selected.map(line)).joined(separator: "\r\n") + "\r\n")
            .write(to: url, atomically: true, encoding: .utf8)
    }
    return report
}

public enum Exporter {
    public static func run(database: URL, output: URL, options: ExportOptions = .init(),
                           progress: (ExportProgress) -> Void = { _ in }) throws -> ExportResult {
        let library = database.resolvingSymlinksInPath()
        let sourceRoot = library.deletingLastPathComponent()
        let root = output.standardizedFileURL.resolvingSymlinksInPath()
        guard root.path != "/", root.path != sourceRoot.path,
              !root.path.hasPrefix(sourceRoot.path + "/"), !sourceRoot.path.hasPrefix(root.path + "/") else {
            throw BackupError("備份資料夾不可和語音備忘錄來源重疊")
        }

        let source = try readLibrary(library)
        guard !source.isEmpty else { throw BackupError("Mac 資料庫尚無錄音。請在 iPhone 和 Mac 開啟語音備忘錄的 iCloud 同步。") }
        try ensureDirectory(root)
        let control = root.appendingPathComponent(".VoiceMemoBackup")
        if !fileExists(control), ["匯出紀錄.csv", "例外報告.csv", ".voice-memo-export"].contains(where: {
            fileExists(root.appendingPathComponent($0))
        }) {
            throw BackupError("此資料夾已有另一套備份的索引或報告，請選擇其他備份資料夾")
        }
        let partials = control.appendingPathComponent("Partials")
        try ensureDirectory(partials)
        let lockURL = control.appendingPathComponent("run.lock")
        let lock = open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw posix(lockURL) }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw BackupError("這個資料夾目前已有備份作業在使用") }
        let indexURL = control.appendingPathComponent("index.sqlite3")
        guard indexURL.resolvingSymlinksInPath().path == indexURL.path else { throw BackupError("索引路徑含有符號連結") }
        let index = try Index(indexURL)

        let fsLimit = pathconf(root.path, _PC_NAME_MAX)
        let limit = fsLimit > 0 ? fsLimit : 255
        var rows = [ReportRow]()
        var tasks = [TaskEntry]()
        for recording in source {
            let title = options.translateFilename ? convertedTitle(recording.title) : recording.title
            let ext = recording.source?.pathExtension ?? ""
            let filename = ext.isEmpty ? title : "\(title).\(ext)"
            var row = ReportRow(recording: recording, filename: filename)
            if (recording.recentlyDeleted && !options.includeRecentlyDeleted)
                || (options.skipCopies && filename.contains("副本")) {
                row.outcome = .skipped
            } else if let audio = recording.source, let date = recording.nanoseconds {
                do {
                    let info = try FileInfo(audio)
                    row.bytes = info.bytes
                    if let issue = filenameIssue(filename, title: title, limit: limit) {
                        row.outcome = .issue
                        row.detail = issue
                    } else {
                        let key = digest(SHA256.hash(data: Data([recording.id, filename, "\(date)", info.stamp,
                                                                 "\(recording.recentlyDeleted)"].joined(separator: "\0").utf8)))
                        tasks.append(TaskEntry(index: rows.count, source: audio, info: info, date: date, key: key))
                    }
                } catch {
                    row.outcome = .missing
                    row.detail = "資料庫有記錄，本機缺少可讀音訊。可開啟 Mac 語音備忘錄等待 iCloud 同步。"
                }
            } else {
                row.outcome = .issue
                row.detail = "來源路徑或錄音日期無法辨識"
            }
            rows.append(row)
        }

        let totalBytes = tasks.reduce(Int64(0)) { $0 + $1.info.bytes }
        let available = freeBytes(root)
        var rootStat = stat()
        guard stat(root.path, &rootStat) == 0 else { throw posix(root) }
        let physicalBytes = tasks.reduce(Int64(0)) { total, task in
            guard task.info.value.st_dev != rootStat.st_dev,
                  !(index.entries[task.key].map { fileExists(root.appendingPathComponent($0.path)) } ?? false) else {
                return total
            }
            let part = partials.appendingPathComponent(task.key + ".part")
            let partialBytes = (try? FileInfo(part).bytes) ?? 0
            return total + max(0, task.info.bytes - partialBytes)
        }
        if physicalBytes > 0, available < physicalBytes + diskReserve, !options.skipIdentical {
            _ = try report(rows, root: root)
            throw BackupError("剩餘空間不足以複製未匯出的錄音")
        }
        let start = ProcessInfo.processInfo.systemUptime
        var processed = Int64(0)
        var verified = Int64(0)
        func update(_ count: Int, _ current: String) {
            let rate = Double(verified) / max(0.001, ProcessInfo.processInfo.systemUptime - start)
            progress(ExportProgress(total: tasks.count, processed: count, totalBytes: totalBytes,
                                    processedBytes: processed, availableBytes: available, bytesPerSecond: rate,
                                    secondsRemaining: rate > 0 ? Double(totalBytes - processed) / rate : nil,
                                    current: current))
        }
        update(0, "")
        do {
            for (position, task) in tasks.enumerated() {
                try Task.checkCancellation()
                var row = rows[task.index]
                do {
                    let known = index.entries[task.key]
                    var outcome = Outcome.pending
                    var entry = known
                    var sourceHash: String?
                    if let known, !known.digest.isEmpty,
                       let target = try? entryURL(known.path, under: root),
                       let current = try? FileInfo(target), current.stamp == known.stamp,
                       current.hasRecordingTime(task.date) {
                        outcome = .existing
                    } else if known == nil, options.skipIdentical {
                        let hash = try verifiedSource(task)
                        sourceHash = hash
                        if let same = index.matching["\(task.info.bytes):\(task.date):\(hash)"],
                           let target = try? entryURL(same.path, under: root),
                           let existing = try? FileInfo(target), existing.stamp == same.stamp {
                            entry = same
                            outcome = .identical
                        }
                    }
                    if outcome == .pending {
                        let category = row.recording.recentlyDeleted ? "最近刪除" : "錄音"
                        let path = try known?.path ?? choosePath(row.filename, category: category, root: root, index: index, limit: limit)
                        let target = try entryURL(path, under: root)
                        try ensureDirectory(target.deletingLastPathComponent())
                        if known == nil {
                            try index.save(IndexEntry(path: path, digest: "", stamp: "", date: task.date,
                                                       bytes: task.info.bytes), key: task.key)
                        }
                        let temp = partials.appendingPathComponent(task.key + ".part")
                        let result = try transfer(task, target: target, temp: temp, expectedHash: sourceHash)
                        entry = IndexEntry(path: path, digest: result.0, stamp: try FileInfo(target).stamp,
                                           date: task.date, bytes: task.info.bytes)
                        outcome = result.1
                        verified += task.info.bytes
                    } else if outcome == .identical {
                        verified += task.info.bytes
                    }
                    if let entry {
                        try index.save(entry, key: task.key)
                        row.relativePath = entry.path
                        row.digest = entry.digest
                    }
                    row.outcome = outcome
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    row.outcome = .issue
                    row.detail = error.localizedDescription
                }
                rows[task.index] = row
                processed += task.info.bytes
                update(position + 1, row.recording.title)
            }
        } catch {
            _ = try? report(rows, root: root)
            throw error
        }
        let url = try report(rows, root: root)
        let counts = Dictionary(grouping: rows, by: \.outcome).mapValues(\.count)
        return ExportResult(copied: counts[.copied] ?? 0, existing: counts[.existing] ?? 0,
                            identical: counts[.identical] ?? 0, skipped: counts[.skipped] ?? 0,
                            missing: counts[.missing] ?? 0, issues: counts[.issue] ?? 0, report: url)
    }
}
