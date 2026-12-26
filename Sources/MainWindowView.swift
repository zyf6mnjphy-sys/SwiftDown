import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum TaskFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case active = "下载中"
    case completed = "已完成"
    var id: String { rawValue }
}

struct MainWindowView: View {
    @ObservedObject var engine: DownloadEngine
    @State private var filter: TaskFilter = .all
    @State private var showAddSheet = false
    @State private var showSettings = false
    @State private var newURLText = ""
    @State private var newFilenameText = ""

    private var filteredTasks: [DownloadTaskItem] {
        switch filter {
        case .all:
            return engine.tasks
        case .active:
            return engine.tasks.filter { $0.status == .downloading || $0.status == .queued || $0.status == .paused || $0.status == .failed }
        case .completed:
            return engine.tasks.filter { $0.status == .completed }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            topToolbar
            Divider()

            if filteredTasks.isEmpty {
                emptyState
            } else {
                List {
                    ForEach(filteredTasks) { task in
                        DownloadRowView(task: task, engine: engine)
                            .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                    }
                }
                .listStyle(.inset)
            }

            Divider()
            statusBar
        }
        .frame(minWidth: 680, minHeight: 460)
        .onDrop(of: [.url, .plainText], isTargeted: nil) { providers in
            handleDrop(providers: providers)
        }
        .sheet(isPresented: $showAddSheet) {
            addDownloadSheet
        }
        .sheet(isPresented: $showSettings) {
            SettingsSheetView(engine: engine)
        }
    }

    private var topToolbar: some View {
        HStack(spacing: 10) {
            Button {
                newURLText = clipboardURLIfAny()
                newFilenameText = ""
                showAddSheet = true
            } label: {
                Label("新建下载", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)

            Picker("", selection: $filter) {
                ForEach(TaskFilter.allCases) { f in
                    Text(f.rawValue).tag(f)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 210)

            Spacer()

            Button {
                engine.resumeAll()
            } label: {
                Image(systemName: "play.fill")
                    .contentShape(Rectangle())
            }
            .help("全部开始")

            Button {
                engine.pauseAll()
            } label: {
                Image(systemName: "pause.fill")
                    .contentShape(Rectangle())
            }
            .help("全部暂停")

            Button {
                engine.clearCompleted()
            } label: {
                Image(systemName: "trash")
                    .contentShape(Rectangle())
            }
            .help("清除已完成记录")

            Button {
                showSettings = true
            } label: {
                Image(systemName: "gearshape")
                    .contentShape(Rectangle())
            }
            .help("设置")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "arrow.down.circle")
                .font(.system(size: 40))
                .foregroundStyle(.secondary.opacity(0.6))
            Text(filter == .all ? "暂无下载任务" : "当前分类没有任务")
                .font(.headline)
            Text("点击左上角「新建下载」、拖入链接，或在 Chrome 中直接点击下载由插件自动接管")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var statusBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 5) {
                Circle()
                    .fill(engine.bridgeReady ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)
                Text(engine.bridgeReady ? "本地桥接已启动 (127.0.0.1:\(DownloadEngine.bridgePort))" : "本地桥接未启动")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if engine.activeCount > 0 {
                Text("进行中 \(engine.activeCount) · \(ByteFormat.speed(engine.totalSpeedBytesPerSec))")
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.tint)
            } else {
                Text("保存目录: \(engine.downloadDirectory)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
    }

    private var addDownloadSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("新建下载")
                .font(.title3.weight(.semibold))

            VStack(alignment: .leading, spacing: 6) {
                Text("下载链接 (HTTP / HTTPS)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("https://example.com/file.dmg", text: $newURLText)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("自定义文件名（留空则自动识别）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("可选", text: $newFilenameText)
                    .textFieldStyle(.roundedBorder)
            }

            HStack {
                Text("保存位置：\(engine.downloadDirectory)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button("取消") { showAddSheet = false }
                    .keyboardShortcut(.cancelAction)
                Button("开始下载") {
                    let trimmed = newURLText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    let name = newFilenameText.trimmingCharacters(in: .whitespacesAndNewlines)
                    engine.enqueue(DownloadRequestPayload(
                        url: trimmed,
                        filename: name.isEmpty ? nil : name,
                        referrer: nil,
                        cookies: nil,
                        userAgent: nil,
                        totalBytes: nil,
                        destinationDirectory: nil
                    ))
                    showAddSheet = false
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(newURLText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 460)
    }

    private func clipboardURLIfAny() -> String {
        guard let str = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              str.hasPrefix("http://") || str.hasPrefix("https://") else { return "" }
        return str
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        for p in providers {
            if p.canLoadObject(ofClass: URL.self) {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    if let url, url.scheme == "http" || url.scheme == "https" {
                        DispatchQueue.main.async {
                            engine.enqueue(DownloadRequestPayload(url: url.absoluteString, filename: nil, referrer: nil, cookies: nil, userAgent: nil, totalBytes: nil, destinationDirectory: nil))
                        }
                    }
                }
                return true
            }
        }
        return false
    }
}

private struct DownloadRowView: View {
    let task: DownloadTaskItem
    @ObservedObject var engine: DownloadEngine

    var body: some View {
        HStack(spacing: 12) {
            Image(nsImage: fileIcon)
                .resizable()
                .frame(width: 32, height: 32)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(task.filename)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if task.connectionCount > 1 && task.status == .downloading {
                        Text("\(task.connectionCount) 线程")
                            .font(.system(size: 10, weight: .medium))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.15), in: Capsule())
                            .foregroundStyle(.tint)
                    }

                    Spacer()
                    statusBadge
                }

                if task.status != .completed {
                    ProgressView(value: task.totalBytes > 0 ? task.progress : 0)
                        .progressViewStyle(.linear)
                        .tint(progressTint)
                }

                HStack(spacing: 10) {
                    if task.status == .completed {
                        Text(ByteFormat.size(task.totalBytes > 0 ? task.totalBytes : task.downloadedBytes))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if task.totalBytes > 0 {
                        Text("\(ByteFormat.size(task.downloadedBytes)) / \(ByteFormat.size(task.totalBytes)) (\(Int(task.progress * 100))%)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    } else {
                        Text("已下载 \(ByteFormat.size(task.downloadedBytes))")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }

                    if task.status == .downloading {
                        Text(ByteFormat.speed(task.speedBytesPerSec))
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.tint)
                        if let eta = task.etaSeconds {
                            Text("剩余 \(ByteFormat.eta(eta))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if let message = task.retryMessage {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else if let err = task.errorMessage, !err.isEmpty {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .lineLimit(1)
                    }

                    Spacer()
                }
            }

            actionButtons
        }
        .padding(.vertical, 4)
    }

    private var fileIcon: NSImage {
        let ext = URL(fileURLWithPath: task.filename).pathExtension
        if !ext.isEmpty {
            return NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? .data)
        }
        return NSWorkspace.shared.icon(for: .data)
    }

    private var progressTint: Color {
        switch task.status {
        case .failed: return .red
        case .paused: return .orange
        default: return .accentColor
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch task.status {
        case .queued:
            if task.retryAt != nil {
                Text("限流").font(.caption2).foregroundStyle(.orange)
            } else {
                Text("排队中").font(.caption2).foregroundStyle(.secondary)
            }
        case .downloading:
            Text("下载中").font(.caption2.weight(.medium)).foregroundStyle(.tint)
        case .paused:
            Text("已暂停").font(.caption2.weight(.medium)).foregroundStyle(.orange)
        case .completed:
            Text("已完成").font(.caption2.weight(.medium)).foregroundStyle(.green)
        case .failed:
            Text("失败").font(.caption2.weight(.medium)).foregroundStyle(.red)
        }
    }

    private var actionButtons: some View {
        HStack(spacing: 6) {
            switch task.status {
            case .downloading, .queued:
                Button { engine.pause(id: task.id) } label: {
                    Image(systemName: "pause.circle")
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("暂停")

            case .paused, .failed:
                Button { engine.resume(id: task.id) } label: {
                    Image(systemName: "play.circle")
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("继续 / 重试")

            case .completed:
                if let path = task.finalFilePath {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                    } label: {
                        Image(systemName: "folder")
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help("在 Finder 中显示")

                    Button {
                        NSWorkspace.shared.open(URL(fileURLWithPath: path))
                    } label: {
                        Image(systemName: "arrow.up.forward.app")
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help("打开文件")
                }
            }

            Button {
                engine.remove(id: task.id, deleteLocalFile: false)
            } label: {
                Image(systemName: "xmark.circle")
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("移除任务")
        }
        .font(.system(size: 15))
    }
}
