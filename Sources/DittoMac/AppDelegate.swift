import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private(set) var popupController: PopupWindowController?
    private var clipboardMonitor: ClipboardMonitor?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Setup database
        do {
            try DatabaseManager.shared.setup()
        } catch {
            let alert = NSAlert()
            alert.messageText = "Database Error"
            alert.informativeText = "Failed to open database: \(error.localizedDescription)"
            alert.alertStyle = .critical
            alert.runModal()
        }

        // Setup popup
        let popup = PopupWindowController()
        self.popupController = popup

        // Setup clipboard monitor
        let monitor = ClipboardMonitor()
        monitor.onNewClip = { entry in
            Task {
                do {
                    let settings = SettingsViewModel.shared
                    if entry.contentType == .image && !settings.captureImages { return }
                    if entry.contentType == .file  && !settings.captureFiles  { return }
                    try await DatabaseManager.shared.store(entry)
                    await ClipsViewModel.shared.refresh()
                } catch {
                    print("Monitor insert error: \(error)")
                }
            }
        }
        monitor.start()
        self.clipboardMonitor = monitor

        // Setup status item
        setupStatusItem()

        // Setup global hotkeys
        ShortcutManager.shared.registerGlobalHotKeys()
        ShortcutManager.shared.onGlobalAction = { [weak self] action in
            self?.handleGlobalAction(action)
        }

        // Wire double-tap paste from ClipRowView
        NotificationCenter.default.addObserver(
            forName: .pasteSelectedClip,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.popupController?.paste() }
        }

        // Request Accessibility — required for CGEvent injection on macOS 14+.
        // The system shows its own dialog if not yet granted; does nothing if already granted.
        requestAccessibilityIfNeeded()
    }

    private func requestAccessibilityIfNeeded() {
        guard !AXIsProcessTrusted() else { return }
        // Clear any stale TCC entry before prompting. tccutil reset is idempotent
        // (safe on first install) and works without sudo on macOS 13+. This is
        // necessary because replacing the binary invalidates the TCC entry even
        // for unsigned path-tracked apps, leaving a stale row that blocks re-grant.
        resetAccessibilityPermission()
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        AXIsProcessTrustedWithOptions(opts)
    }

    @discardableResult
    private func resetAccessibilityPermission() -> Bool {
        let reset = Process()
        reset.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        reset.arguments = ["reset", "Accessibility", Bundle.main.bundleIdentifier ?? "com.dittomac.app"]
        try? reset.run()
        reset.waitUntilExit()
        return reset.terminationStatus == 0
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    // MARK: Status Item

    private var statusMenu: NSMenu?

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        guard let button = statusItem?.button else { return }

        // Try a few SF Symbols in order; older macOS may not have all of them.
        let symbolNames = ["clipboard", "doc.on.clipboard", "list.clipboard", "doc.on.doc"]
        var iconImage: NSImage?
        for name in symbolNames {
            if let img = NSImage(systemSymbolName: name, accessibilityDescription: "DittoMac") {
                iconImage = img
                break
            }
        }
        if let img = iconImage {
            img.isTemplate = true
            button.image = img
        } else {
            // Last-resort fallback so the status item is never blank/invisible.
            button.title = "📋"
        }
        // Left-click → popup, right-click → menu
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        button.target = self
        button.action = #selector(statusButtonClicked(_:))

        let menu = NSMenu()
        let openItem = NSMenuItem(title: "Open DittoMac", action: #selector(togglePopup), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)
        menu.addItem(.separator())
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        menu.addItem(.separator())
        let clearItem = NSMenuItem(title: "Clear History…", action: #selector(clearHistory), keyEquivalent: "")
        clearItem.target = self
        menu.addItem(clearItem)
        menu.addItem(.separator())
        let accessibilityItem = NSMenuItem(title: "Reset Accessibility Permission…", action: #selector(resetAccessibility), keyEquivalent: "")
        accessibilityItem.target = self
        menu.addItem(accessibilityItem)
        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Quit DittoMac", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)
        statusMenu = menu
    }

    @objc private func statusButtonClicked(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else { return }
        if event.type == .rightMouseUp {
            // Show the context menu on right-click
            statusItem?.menu = statusMenu
            sender.performClick(nil)
            statusItem?.menu = nil
        } else {
            togglePopup()
        }
    }

    // MARK: Actions

    @objc func togglePopup() {
        guard let popup = popupController else { return }
        if popup.isVisible {
            popup.dismiss()
        } else {
            popup.show(relativeTo: statusItem?.button)
        }
    }

    @objc func openSettings() {
        SettingsWindowController.shared.show()
    }

    @objc private func resetAccessibility() {
        resetAccessibilityPermission()
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        AXIsProcessTrustedWithOptions(opts)
    }

    @objc private func clearHistory() {
        let alert = NSAlert()
        alert.messageText = "Clear Clipboard History?"
        alert.informativeText = "All clips except pinned ones will be permanently deleted."
        alert.addButton(withTitle: "Clear")
        alert.addButton(withTitle: "Cancel")
        alert.alertStyle = .warning
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task {
            try? await DatabaseManager.shared.clearHistory()
            await ClipsViewModel.shared.refresh()
        }
    }

    private func handleGlobalAction(_ action: ShortcutAction) {
        switch action {
        case .togglePopup:  togglePopup()
        case .openSettings: openSettings()
        default: break
        }
    }

}
