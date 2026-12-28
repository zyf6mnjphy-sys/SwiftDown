import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private lazy var engine = DownloadEngine()
    private var bridge: LocalBridgeServer?
    private var hubBridge: ToolHubBridge?
    private var statusItem: NSStatusItem?
    private var appearanceObservation: NSKeyValueObservation?
    private var displayedStatus: StatusDisplay?
    private let menuPanel = MenuBarPanelController()
    private var mainWindow: NSWindow?
    private var lastStatusAt = -Double.infinity
    private var pendingStatus: DispatchWorkItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if ToolHubBridge.hasEarlierInstance(of: DownloadEngine.bundleId) {
            NSApp.terminate(nil)
            return
        }

        NSApp.setActivationPolicy(.accessory)

        let bridge = LocalBridgeServer(engine: engine) { [weak self] in
            self?.showMainWindow()
        }
        self.bridge = bridge
        bridge.start()

        engine.onNewDownloadAdded = { [weak self] _ in
            guard let self else { return }
            if self.engine.openWindowOnNewDownload {
                self.showMainWindow()
            }
        }
        engine.onStatsChanged = { [weak self] in
            self?.updateStatusBarTitle()
            self?.scheduleHubStatus()
        }
        engine.onTaskStateChanged = { [weak self] in
            self?.updateStatusBarTitle()
            self?.publishHubStatus()
        }

        setupMenuBar()
        let hubBridge = ToolHubBridge(
            tool: "swiftdown",
            onMergedMode: { _ in }, // Keep SwiftDown visible independently of ToolHub.
            onRequestStatus: { [weak self] in self?.publishHubStatus() },
            onCommand: { [weak self] in self?.handleHubCommand($0, anchorRect: $1) }
        )
        self.hubBridge = hubBridge
        hubBridge.start()
        MacUpdater.shared.start()

        let isBackground = CommandLine.arguments.contains("--background")
        if !isBackground {
            showMainWindow()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        appearanceObservation = nil
        guard let bridge else { return }
        hubBridge?.stop()
        pendingStatus?.cancel()
        engine.onTaskStateChanged = nil
        engine.pauseAll()
        bridge.stop()
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = statusItem?.button {
            btn.title = ""
            btn.imagePosition = .imageLeading
            btn.action = #selector(togglePopover(_:))
            btn.target = self
            appearanceObservation = btn.observe(\.effectiveAppearance) { [weak self] _, _ in
                DispatchQueue.main.async { self?.updateStatusBarTitle() }
            }
        }
        updateStatusBarTitle()
    }

    private func updateStatusBarTitle() {
        guard let btn = statusItem?.button else { return }
        let speed = engine.activeCount > 0 ? engine.totalSpeedBytesPerSec : nil
        updateStatusButton(btn, speed: speed, unread: engine.hasUnreadCompletion)
    }

    private struct StatusDisplay: Equatable {
        let speedText: String?
        let unread: Bool
        let isDark: Bool
    }

    func updateStatusButton(_ button: NSButton, speed: Double?, unread: Bool) {
        // AppKit temporarily changes effectiveAppearance while snapshotting a status item.
        // Writing back the same content would trigger another snapshot and KVO callback.
        let display = StatusDisplay(
            speedText: speed.map(Self.compactSpeedText),
            unread: unread,
            isDark: (speed != nil || unread) && button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        )
        guard display != displayedStatus, let image = Self.statusImage(display) else { return }
        if displayedStatus?.unread != unread {
            button.toolTip = unread ? "SwiftDown · 有已完成的下载" : "SwiftDown"
        }
        displayedStatus = display
        button.image = image
    }

    private static func compactSpeedText(_ bps: Double) -> String {
        if bps >= 1_073_741_824 { return String(format: "%.1fG", bps / 1_073_741_824) }
        if bps >= 10_485_760 { return String(format: "%.0fM", bps / 1_048_576) }
        if bps >= 1_048_576 { return String(format: "%.1fM", bps / 1_048_576) }
        if bps >= 1024 { return String(format: "%.0fK", bps / 1024) }
        return "\(max(0, Int(bps)))B"
    }

    private static func statusImage(_ display: StatusDisplay) -> NSImage? {
        let active = display.speedText != nil
        let unread = display.unread
        let isDark = display.isDark
        let symbol = active ? "arrow.down.circle.fill" : "arrow.down.circle"
        guard let icon = NSImage(systemSymbolName: symbol, accessibilityDescription: "SwiftDown")?
            .withSymbolConfiguration(.init(pointSize: active ? 10.5 : 15, weight: active ? .semibold : .regular))
        else { return nil }

        let color: NSColor = isDark ? .white : .black
        let text = display.speedText as NSString?
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .semibold),
            .foregroundColor: color.withAlphaComponent(0.95)
        ]
        let textWidth = text?.size(withAttributes: attrs).width ?? 0
        let width = active ? ceil(max(26, textWidth + 4)) : 22
        let limit: CGFloat = active ? 10.5 : 18
        let scale = min(limit / icon.size.width, limit / icon.size.height)
        let symbolSize = NSSize(width: icon.size.width * scale, height: icon.size.height * scale)
        // Use the same symbol and canvas for both idle states so acknowledging a badge never resizes the icon.
        let symbolRect = NSRect(x: (width - symbolSize.width) / 2,
                                y: active ? 10.8 : (22 - symbolSize.height) / 2,
                                width: symbolSize.width, height: symbolSize.height)
        let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        let image = NSImage(size: NSSize(width: width, height: 22), flipped: false) { rect in
            icon.draw(in: symbolRect, from: .zero, operation: .sourceOver, fraction: 0.95)
            color.setFill()
            symbolRect.fill(using: .sourceAtop)
            text?.draw(at: NSPoint(x: round((width - textWidth) / 2), y: 0.5), withAttributes: attrs)
            if unread {
                let size: CGFloat = active ? 5.5 : 6
                let badge = NSRect(x: rect.maxX - size - 1, y: rect.maxY - size - 1,
                                   width: size, height: size)
                // An inset, opaque keyline keeps the dot distinct on dark and colored menu bars.
                NSColor.white.setFill()
                NSBezierPath(ovalIn: badge.insetBy(dx: -0.75, dy: -0.75)).fill()
                appearance?.performAsCurrentDrawingAppearance {
                    NSColor.systemRed.setFill()
                    NSBezierPath(ovalIn: badge).fill()
                }
            }
            return true
        }
        image.isTemplate = !active && !unread
        return image
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let btn = statusItem?.button else { return }
        menuPanel.toggle(key: "swiftdown", anchorButton: btn) { menuContent() }
        if menuPanel.isShown { engine.clearUnreadCompletion() }
    }

    private func menuContent() -> MenuBarPopoverView {
        MenuBarPopoverView(
            engine: engine,
            onOpenMainWindow: { [weak self] in self?.showMainWindow() },
            onQuit: { NSApp.terminate(nil) }
        )
    }

    private func handleHubCommand(_ action: String, anchorRect: NSRect?) {
        switch action {
        case "openPanel":
            if let anchorRect {
                engine.clearUnreadCompletion()
                menuPanel.show(key: "swiftdown", anchorRect: anchorRect, content: menuContent())
            }
        case "closePanel": menuPanel.close()
        case "openMainWindow": showMainWindow()
        case "pauseAll": engine.pauseAll()
        case "resumeAll": engine.resumeAll()
        case "quit": NSApp.terminate(nil)
        default: break
        }
    }

    private func scheduleHubStatus() {
        guard engine.activeCount > 0, pendingStatus == nil else { return }
        let remaining = 0.7 - (ProcessInfo.processInfo.systemUptime - lastStatusAt)
        guard remaining > 0 else {
            publishHubStatus()
            return
        }
        let work = DispatchWorkItem { [weak self] in self?.publishHubStatus() }
        pendingStatus = work
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)
    }

    private func publishHubStatus() {
        pendingStatus?.cancel()
        pendingStatus = nil
        lastStatusAt = ProcessInfo.processInfo.systemUptime
        hubBridge?.publish(Self.hubStatus(for: engine.tasks))
    }

    static func hubStatus(for tasks: [DownloadTaskItem]) -> [String: Any] {
        let active = tasks.filter { $0.status == .downloading }
        let top = active.first ?? tasks.first
        return [
            "standalone": true,
            "activeCount": active.count,
            "totalSpeed": active.reduce(0.0) { $0 + $1.speedBytesPerSec },
            "taskCount": tasks.count,
            "pausedCount": tasks.filter { $0.status == .paused }.count,
            "completedCount": tasks.filter { $0.status == .completed }.count,
            "topTaskName": top?.filename ?? "",
            "topTaskProgress": top?.progress ?? 0.0
        ]
    }

    func showMainWindow() {
        engine.clearUnreadCompletion()
        menuPanel.close()
        if let win = mainWindow {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let vc = NSHostingController(rootView: MainWindowView(engine: engine))
        let win = NSWindow(contentViewController: vc)
        win.title = "SwiftDown · 轻量下载管理器"
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        win.setContentSize(NSSize(width: 720, height: 480))
        win.center()
        win.isReleasedWhenClosed = false
        self.mainWindow = win
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
