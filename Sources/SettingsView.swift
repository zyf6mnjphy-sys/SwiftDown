import SwiftUI
import AppKit

struct SettingsSheetView: View {
    @ObservedObject var engine: DownloadEngine
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("下载设置") {
                    HStack {
                        LabeledContent("保存目录", value: engine.downloadDirectory)
                        Button("选择…") { chooseDirectory() }
                    }
                    Stepper("最大同时下载数：\(engine.maxConcurrentDownloads)", value: $engine.maxConcurrentDownloads, in: 1...8)
                    Stepper("单文件分片线程数：\(engine.segmentsPerDownload)", value: $engine.segmentsPerDownload, in: 1...16)
                    Toggle("收到新下载时弹出主窗口", isOn: $engine.openWindowOnNewDownload)
                }
                Section("系统与浏览器接管") {
                    Toggle("登录时自动启动（LaunchAgent）", isOn: Binding(
                        get: { engine.launchAtLogin }, set: engine.updateLaunchAgent(enabled:)
                    ))
                    LabeledContent("兼容插件", value: "Chrome 官方 FDM 插件 (org.freedownloadmanager.fdm5.cnh)")
                    LabeledContent("本地桥接地址", value: "http://127.0.0.1:\(DownloadEngine.bridgePort)")
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Button("在 Finder 中打开下载目录") {
                    NSWorkspace.shared.open(URL(fileURLWithPath: engine.downloadDirectory))
                }
                Spacer()
                Button("完成") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
            .padding(12)
        }
        .frame(width: 480, height: 340)
        .onAppear(perform: engine.refreshLaunchAtLogin)
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            engine.downloadDirectory = url.path
        }
    }
}
