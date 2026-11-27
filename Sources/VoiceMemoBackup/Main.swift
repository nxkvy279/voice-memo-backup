import AppKit
import SwiftUI
import VoiceMemoBackupCore

@MainActor
final class BackupModel: ObservableObject {
    @Published var database: URL?
    @Published var devices: [String] = []
    @Published var result: ExportResult?
    @Published var progress: ExportProgress?
    @Published var failure: String?
    @Published var isRunning = false
    private var running: Task<Void, Never>?
    private var useCustomSource = false

    init() { refresh() }

    func refresh() {
        let connected = USBDevices.names()
        if devices != connected { devices = connected }
        if !useCustomSource {
            let automaticSource = SourceLibrary.localDatabase()
            if database != automaticSource { database = automaticSource }
        }
    }

    func chooseSource() {
        let panel = NSOpenPanel()
        panel.title = "選擇包含語音備忘錄資料庫的資料夾"
        panel.prompt = "選擇資料夾"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        guard let selected = SourceLibrary.database(in: folder) else {
            failure = "此資料夾找不到 CloudRecordings.db 或 Recordings.db。"
            return
        }
        useCustomSource = true
        database = selected
        failure = nil
    }

    func openVoiceMemos() {
        if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.VoiceMemos") {
            NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    func start(output: URL, options: ExportOptions) {
        guard let database, !isRunning else { return }
        result = nil
        failure = nil
        progress = nil
        isRunning = true
        running = Task.detached(priority: .userInitiated) { [self] in
            do {
                var last = -Double.infinity
                let result = try Exporter.run(database: database, output: output, options: options) { progress in
                    let now = ProcessInfo.processInfo.systemUptime
                    if progress.processed == progress.total || now - last >= 0.18 {
                        last = now
                        Task { @MainActor in self.progress = progress }
                    }
                }
                await complete(result: result, error: nil)
            } catch is CancellationError {
                await complete(result: nil, error: "已停止。下次備份會從上次進度繼續。")
            } catch {
                await complete(result: nil, error: error.localizedDescription)
            }
        }
    }

    private func complete(result: ExportResult?, error: String?) {
        self.result = result
        failure = error
        isRunning = false
        running = nil
    }

    func cancel() { running?.cancel() }
}

@main
struct VoiceMemoBackupApp: App {
    var body: some Scene {
        WindowGroup {
            BackupWindow()
        }
        .windowResizability(.contentSize)
        .commands { CommandGroup(replacing: .newItem) {} }
    }
}

private struct BackupWindow: View {
    @StateObject private var model = BackupModel()
    @AppStorage("output") private var outputPath =
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Music/Voice Memo Backup").path
    @AppStorage("translateFilename") private var translateFilename = false
    @AppStorage("skipCopies") private var skipCopies = false
    @AppStorage("skipIdentical") private var skipIdentical = false
    @AppStorage("includeRecentlyDeleted") private var includeRecentlyDeleted = false
    @State private var settings = false

    private var output: URL { URL(fileURLWithPath: outputPath, isDirectory: true) }
    private let refreshTimer = Timer.publish(every: 3, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 14) {
                Image(systemName: "waveform")
                    .font(.system(size: 25, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 49, height: 49)
                    .background(.indigo, in: RoundedRectangle(cornerRadius: 13))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("語音備忘錄備份").font(.system(size: 24, weight: .semibold))
                    Text("將 Mac 已同步的原始錄音匯出成檔案").foregroundStyle(.secondary)
                }
                Spacer()
            }

            VStack(spacing: 0) {
                statusRow(symbol: "cable.connector", title: "USB 裝置",
                          subtitle: model.devices.isEmpty ? "未偵測到有線連接" : model.devices.joined(separator: "、") + " 已連接")
                Divider().padding(.leading, 44)
                statusRow(symbol: "internaldrive", title: "匯出來源",
                          subtitle: model.database == nil ? "尚未找到 Mac 的語音備忘錄資料庫" : "Mac 語音備忘錄本機資料庫")
            }
            .padding(.horizontal, 14)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 11))
            Text("先在 iPhone 與 Mac 開啟語音備忘錄的 iCloud 同步。USB 用於辨識裝置。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                Image(systemName: "folder").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text("備份位置").fontWeight(.medium)
                    Text((outputPath as NSString).abbreviatingWithTildeInPath)
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                        .help(outputPath)
                }
                Spacer(minLength: 15)
                Button("選擇資料夾…") { chooseOutput() }.disabled(model.isRunning)
            }

            DisclosureGroup("匯出選項", isExpanded: $settings) {
                VStack(alignment: .leading, spacing: 9) {
                    Toggle("將標題中的日期斜線改成月日、半形冒號改成連字號", isOn: $translateFilename)
                    Toggle("略過檔名含「副本」的錄音", isOn: $skipCopies)
                    Toggle("相同內容及錄音時間沿用同一份檔案", isOn: $skipIdentical)
                    Toggle("包含「最近刪除」", isOn: $includeRecentlyDeleted)
                    Button("指定其他錄音資料庫資料夾…") { model.chooseSource() }
                }
                .padding(.top, 10)
            }
            .disabled(model.isRunning)

            if let progress = model.progress, model.isRunning {
                VStack(alignment: .leading, spacing: 7) {
                    ProgressView(value: progress.fraction)
                        .accessibilityLabel("備份進度")
                    Text(progressText(progress))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            } else if model.isRunning {
                ProgressView("讀取錄音清單與磁碟空間…")
                    .controlSize(.small)
            }

            if let result = model.result {
                VStack(alignment: .leading, spacing: 5) {
                    Label("新增 \(result.copied) 筆，已完成 \(result.existing) 筆，沿用 \(result.identical) 筆",
                          systemImage: result.missing + result.issues > 0 ? "exclamationmark.circle" : "checkmark.circle")
                        .fontWeight(.medium)
                    if result.skipped + result.missing + result.issues > 0 {
                        Text("依設定略過 \(result.skipped) 筆，缺少本機音訊 \(result.missing) 筆，例外 \(result.issues) 筆")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            }

            if let error = model.failure {
                Label(error, systemImage: "info.circle")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()
            HStack {
                Button("開啟 Mac 語音備忘錄") { model.openVoiceMemos() }
                Spacer()
                if model.isRunning {
                    Button("停止") { model.cancel() }
                } else {
                    if let result = model.result {
                        Button("匯出紀錄") { NSWorkspace.shared.open(result.report) }
                        Button("開啟備份資料夾") { NSWorkspace.shared.open(result.report.deletingLastPathComponent()) }
                    }
                    Button("開始備份") { begin() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(model.database == nil)
                }
            }
        }
        .padding(26)
        .frame(width: 610)
        .onReceive(refreshTimer) { _ in model.refresh() }
    }

    private func statusRow(symbol: String, title: String, subtitle: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).frame(width: 24).foregroundStyle(.indigo)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.medium)
                Text(subtitle).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.vertical, 11)
    }

    private func chooseOutput() {
        let panel = NSOpenPanel()
        panel.prompt = "使用此資料夾"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = output.deletingLastPathComponent()
        if panel.runModal() == .OK, let folder = panel.url { outputPath = folder.path }
    }

    private func begin() {
        var options = ExportOptions()
        options.translateFilename = translateFilename
        options.skipCopies = skipCopies
        options.skipIdentical = skipIdentical
        options.includeRecentlyDeleted = includeRecentlyDeleted
        model.start(output: output, options: options)
    }

    private func progressText(_ progress: ExportProgress) -> String {
        let total = ByteCountFormatter.string(fromByteCount: progress.totalBytes, countStyle: .file)
        let available = ByteCountFormatter.string(fromByteCount: progress.availableBytes, countStyle: .file)
        let speed = String(format: "%.1f MB/s", progress.bytesPerSecond / 1_000_000)
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.hour, .minute, .second]
        formatter.unitsStyle = .abbreviated
        let eta = progress.secondsRemaining.flatMap { formatter.string(from: ceil($0)) } ?? "—"
        return "\(progress.processed)/\(progress.total) 筆 · \(total) · \(Int(progress.fraction * 100))% · \(speed) · 剩餘 \(eta) · 可用 \(available)"
    }
}
