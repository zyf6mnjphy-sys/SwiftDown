import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Sleek 320pt XStats-style high-density SwiftDown menu bar panel.
struct MenuBarPopoverView: View {
    @ObservedObject var engine: DownloadEngine
    let onOpenMainWindow: () -> Void
    let onQuit: () -> Void

    @State private var showQuickAdd = false
    @State private var quickURL = ""

    private var hasRunning: Bool {
        engine.tasks.contains { $0.status == .downloading || $0.status == .queued }
    }
    private var hasPausedOrFailed: Bool {
        engine.tasks.contains { $0.status == .paused || $0.status == .failed }
    }
    private var hasCompleted: Bool {
        engine.tasks.contains { $0.status == .completed }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            compactHeader

            if showQuickAdd {
                quickAddBar
            }

            if engine.tasks.isEmpty {
                emptyBox
            } else {
                VStack(spacing: 6) {
                    ForEach(engine.tasks.prefix(6)) { task in
                        CompactDownloadCard(task: task, engine: engine)
                    }
                }
            }

            compactFooter
        }
        .padding(10)
        .frame(width: 320)
    }

    // MARK: - Compact Header

    private var compactHeader: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.tint)

            Text("SwiftDown")
                .font(.system(size: 13, weight: .bold))

            if engine.activeCount > 0 {
                Text(ByteFormat.speed(engine.totalSpeedBytesPerSec))
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Color.accentColor.opacity(0.16), in: Capsule())
                    .foregroundStyle(.tint)
            } else if !engine.tasks.isEmpty {
                Text("\(engine.tasks.count) 项")
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 2)

            iconBtn(showQuickAdd ? "xmark" : "plus", help: "新建下载") {
                if !showQuickAdd {
                    quickURL = clipboardHTTPURL()
                }
                showQuickAdd.toggle()
            }

            if hasRunning {
                iconBtn("pause.fill", help: "全部暂停") { engine.pauseAll() }
            } else if hasPausedOrFailed {
                iconBtn("play.fill", help: "全部继续") { engine.resumeAll() }
            }

            iconBtn("macwindow", help: "打开主窗口") { onOpenMainWindow() }
            iconBtn("arrow.down.circle", help: "检查更新…") { MacUpdater.shared.check() }
                .accessibilityLabel("检查更新…")
            iconBtn("power", help: "退出 SwiftDown") { onQuit() }
        }
    }

    private func iconBtn(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .medium))
                .frame(width: 20, height: 19)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    // MARK: - Inline Quick Add Bar

    private var quickAddBar: some View {
        HStack(spacing: 5) {
            TextField("粘贴 http/https 下载链接…", text: $quickURL)
                .textFieldStyle(.plain)
                .font(.system(size: 11))
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                .onSubmit { submitQuickAdd() }

            Button(action: submitQuickAdd) {
                Text("下载")
                    .font(.system(size: 10.5, weight: .semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 5))
                    .foregroundStyle(.white)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(quickURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func submitQuickAdd() {
        let trimmed = quickURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") else { return }
        engine.enqueue(DownloadRequestPayload(
            url: trimmed,
            filename: nil,
            referrer: nil,
            cookies: nil,
            userAgent: nil,
            totalBytes: nil,
            destinationDirectory: nil
        ))
        quickURL = ""
        showQuickAdd = false
    }

    private func clipboardHTTPURL() -> String {
        guard let str = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              str.hasPrefix("http://") || str.hasPrefix("https://") else { return "" }
        return str
    }

    // MARK: - Empty Box & Footer

    private var emptyBox: some View {
        HStack(spacing: 8) {
            Image(systemName: "tray")
                .font(.system(size: 14))
                .foregroundStyle(.secondary.opacity(0.7))
            VStack(alignment: .leading, spacing: 1) {
                Text("暂无下载任务")
                    .font(.system(size: 11.5, weight: .medium))
                Text("Chrome 点击下载自动静默接管，或点右上角 + 粘贴链接")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(10)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var compactFooter: some View {
        HStack(spacing: 6) {
            Button {
                NSWorkspace.shared.open(URL(fileURLWithPath: engine.downloadDirectory))
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "folder")
                        .font(.system(size: 9.5))
                    Text((engine.downloadDirectory as NSString).abbreviatingWithTildeInPath)
                        .font(.system(size: 9.5, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("在 Finder 中打开下载目录")

            Spacer(minLength: 4)

            if hasCompleted {
                Button { engine.clearCompleted() } label: {
                    Text("清已完成")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            if engine.tasks.count > 6 {
                Button(action: onOpenMainWindow) {
                    Text("全部(\(engine.tasks.count))")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.tint)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 1)
    }
}

// MARK: - High-Density Download Task Card

private struct CompactDownloadCard: View {
    let task: DownloadTaskItem
    @ObservedObject var engine: DownloadEngine
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 8) {
            // File type icon + clickable main area -> reveals in Finder / opens folder
            HStack(spacing: 7) {
                Image(nsImage: fileIcon)
                    .resizable()
                    .frame(width: 24, height: 24)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Text(task.filename)
                            .font(.system(size: 11.5, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Spacer(minLength: 2)
                        statusPill
                    }

                    if task.status != .completed {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.primary.opacity(0.09))
                                Capsule()
                                    .fill(barColor)
                                    .frame(width: max(task.progress > 0 ? 3 : 0, geo.size.width * CGFloat(task.progress)))
                            }
                        }
                        .frame(height: 4)
                    }

                    HStack(spacing: 6) {
                        Text(primaryMetaText)
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(task.status == .failed ? .red : .secondary)
                            .lineLimit(1)

                        Spacer(minLength: 2)

                        if task.status == .downloading {
                            Text(ByteFormat.speed(task.speedBytesPerSec))
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.tint)
                            if let eta = task.etaSeconds {
                                Text(ByteFormat.eta(eta))
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { revealInFinder() }
            .help(task.status == .completed ? "点击在 Finder 中定位此文件" : "点击打开保存文件夹")

            // Direct Pause / Resume / Finder / Remove controls
            HStack(spacing: 4) {
                switch task.status {
                case .downloading, .queued:
                    actionCircle("pause.fill", color: .orange, help: "暂停下载") {
                        engine.pause(id: task.id)
                    }
                case .paused:
                    actionCircle("play.fill", color: .accentColor, help: "恢复下载") {
                        engine.resume(id: task.id)
                    }
                case .failed:
                    actionCircle("arrow.clockwise", color: .orange, help: "重试下载") {
                        engine.resume(id: task.id)
                    }
                case .completed:
                    actionCircle("folder.fill", color: .accentColor, help: "在 Finder 中显示") {
                        revealInFinder()
                    }
                }

                Button {
                    engine.remove(id: task.id, deleteLocalFile: false)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.secondary.opacity(isHovering ? 0.9 : 0.45))
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("移除记录")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(
            Color.primary.opacity(isHovering ? 0.075 : 0.045),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.75)
        )
        .onHover { isHovering = $0 }
    }

    private func actionCircle(_ symbol: String, color: Color, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(color)
                .frame(width: 22, height: 22)
                .background(color.opacity(0.15), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func revealInFinder() {
        let fm = FileManager.default
        if let finalPath = task.finalFilePath, fm.fileExists(atPath: finalPath) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: finalPath)])
        } else if fm.fileExists(atPath: task.tempFilePath) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: task.tempFilePath)])
        } else {
            NSWorkspace.shared.open(URL(fileURLWithPath: task.destinationDirectory))
        }
    }

    private var fileIcon: NSImage {
        let ext = URL(fileURLWithPath: task.filename).pathExtension
        if !ext.isEmpty {
            return NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? .data)
        }
        return NSWorkspace.shared.icon(for: .data)
    }

    private var barColor: Color {
        switch task.status {
        case .failed: return Color(red: 0.95, green: 0.32, blue: 0.34)
        case .paused: return Color(red: 0.96, green: 0.68, blue: 0.20)
        default: return Color.accentColor
        }
    }

    @ViewBuilder
    private var statusPill: some View {
        switch task.status {
        case .downloading:
            if task.connectionCount > 1 {
                pill("\(task.connectionCount)线程", color: .accentColor)
            } else {
                pill("\(Int(task.progress * 100))%", color: .accentColor)
            }
        case .queued:
            if task.retryAt != nil {
                pill("限流", color: .orange)
            } else {
                pill("排队", color: .secondary)
            }
        case .paused:
            pill("已暂停", color: .orange)
        case .completed:
            pill("已完成", color: .green)
        case .failed:
            pill("失败", color: .red)
        }
    }

    private func pill(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
            .padding(.horizontal, 4.5)
            .padding(.vertical, 1)
            .background(color.opacity(0.16), in: Capsule())
            .foregroundStyle(color)
    }

    private var primaryMetaText: String {
        if let message = task.retryMessage { return message }
        switch task.status {
        case .completed:
            return ByteFormat.size(task.totalBytes > 0 ? task.totalBytes : task.downloadedBytes) + " · 点击定位"
        case .failed:
            return task.errorMessage ?? "下载失败"
        default:
            if task.totalBytes > 0 {
                return "\(ByteFormat.size(task.downloadedBytes))/\(ByteFormat.size(task.totalBytes)) (\(Int(task.progress * 100))%)"
            }
            return "已下 \(ByteFormat.size(task.downloadedBytes))"
        }
    }
}
