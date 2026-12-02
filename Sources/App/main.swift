import AppKit
import SwiftUI

private final class StatusPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private let popover = StatusPanel(contentRect: NSRect(x: 0, y: 0, width: 336, height: 325),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
    private let popoverLayout = PopoverLayout()
    private var popoverHeight: CGFloat = 325
    private var dismissMonitor: Any?
    private var model: AppModel?
    private var settingsWindow: NSWindow?
    private var terminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        installEditingShortcuts()
        let model = AppModel()
        self.model = model
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem = item
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "lightbulb", accessibilityDescription: "Codex WiZ Light")
            button.image?.isTemplate = true
            button.setAccessibilityLabel("Codex WiZ Light")
            button.toolTip = "Codex WiZ Light"
            button.target = self
            button.action = #selector(togglePopover)
        }
        configurePopover(model)
        if !UserDefaults.standard.bool(forKey: "showedSetupPopover") {
            UserDefaults.standard.set(true, forKey: "showedSetupPopover")
            Task { showPopover() }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPopover()
        return false
    }

    private func configurePopover(_ model: AppModel) {
        popover.title = "Codex WiZ Light"
        popover.level = .popUpMenu
        popover.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        popover.isOpaque = false
        popover.backgroundColor = .clear
        popover.hasShadow = true
        popover.hidesOnDeactivate = false
        popover.isMovable = false

        let material = NSVisualEffectView()
        material.material = .popover
        material.blendingMode = .behindWindow
        material.state = .active
        material.wantsLayer = true
        material.layer?.cornerRadius = 16
        material.layer?.masksToBounds = true

        let content = LightPopover(
            model: model, lighting: model.lighting, layout: popoverLayout,
            openSettings: { [weak self] in self?.showSettings() },
            quit: { NSApplication.shared.terminate(nil) }
        )
        .onGeometryChange(for: CGFloat.self, of: { ceil($0.size.height) }) { [weak self] height in
            guard let self, height > 0 else { return }
            self.popoverHeight = height
            if self.popover.isVisible { self.positionPopover() }
        }
        let hosting = NSHostingView(rootView: content)
        hosting.sizingOptions = []
        hosting.translatesAutoresizingMaskIntoConstraints = false
        material.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: material.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: material.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: material.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: material.bottomAnchor)
        ])
        popover.contentView = material
    }

    @objc private func togglePopover() {
        if popover.isVisible { dismissPopover() }
        else { showPopover() }
    }

    private func showPopover() {
        guard !popover.isVisible, positionPopover() else { return }
        model?.refreshHooks()
        popoverLayout.reopen()
        NSApplication.shared.activate()
        positionPopover()
        popover.makeKeyAndOrderFront(nil)

        dismissMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53, event.window === self.popover {
                    self.dismissPopover()
                    return nil
                }
            } else if let window = event.window,
                      window !== self.popover, window.parent !== self.popover,
                      window !== self.statusItem?.button?.window {
                self.dismissPopover()
            }
            return event
        }
    }

    private func dismissPopover() {
        if let dismissMonitor {
            NSEvent.removeMonitor(dismissMonitor)
            self.dismissMonitor = nil
        }
        popover.orderOut(nil)
    }

    func applicationDidResignActive(_ notification: Notification) { dismissPopover() }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        if popover.isVisible { positionPopover() }
        if let settingsWindow, settingsWindow.isVisible {
            fitSettingsWindow(settingsWindow, on: settingsWindow.screen ?? menuScreen)
        }
    }

    private var menuScreen: NSScreen? { statusItem?.button?.window?.screen ?? NSScreen.main }

    @discardableResult
    private func positionPopover() -> Bool {
        guard let button = statusItem?.button, let window = button.window,
              let screen = window.screen ?? NSScreen.main else { return false }
        let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
        let visible = screen.visibleFrame
        popoverLayout.fit(below: anchor, in: visible)
        let frame = popoverLayout.panelFrame(height: popoverHeight, below: anchor, in: visible)
        if frame != popover.frame { popover.setFrame(frame, display: popover.isVisible) }
        return true
    }

    private func showSettings() {
        guard let model else { return }
        dismissPopover()
        if settingsWindow?.isVisible != true {
            let content = NSHostingController(rootView: SettingsView(model: model, lighting: model.lighting))
            let window = NSWindow(contentViewController: content)
            window.styleMask = [.titled, .closable, .resizable]
            window.title = "Codex WiZ Light Settings"
            window.isReleasedWhenClosed = false
            window.contentMinSize = NSSize(width: 300, height: 180)
            window.setContentSize(NSSize(width: 460, height: 620))
            settingsWindow = window
            if let screen = menuScreen {
                let visible = screen.visibleFrame
                window.setFrameOrigin(NSPoint(x: visible.midX - window.frame.width / 2,
                                              y: visible.midY - window.frame.height / 2))
            }
        }
        NSApplication.shared.activate()
        if let settingsWindow {
            fitSettingsWindow(settingsWindow, on: menuScreen)
            settingsWindow.makeKeyAndOrderFront(nil)
        }
    }

    private func fitSettingsWindow(_ window: NSWindow, on screen: NSScreen?) {
        guard let visible = screen?.visibleFrame.insetBy(dx: 8, dy: 8), !visible.isEmpty else { return }
        var frame = window.frame
        frame.size.width = min(frame.width, visible.width)
        frame.size.height = min(frame.height, visible.height)
        frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        if frame != window.frame { window.setFrame(frame, display: true) }
    }

    private func installEditingShortcuts() {
        // An accessory app still needs the standard responder shortcuts for its text field.
        let menu = NSMenu()
        let appItem = NSMenuItem(title: "Codex WiZ Light", action: nil, keyEquivalent: "")
        appItem.submenu = NSMenu(title: "Codex WiZ Light")
        menu.addItem(appItem)
        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        menu.addItem(editItem)
        NSApplication.shared.mainMenu = menu
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        guard !terminating else { return .terminateLater }
        terminating = true
        Task {
            await model.lighting.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
