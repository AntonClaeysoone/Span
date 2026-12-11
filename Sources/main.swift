import AppKit
import Carbon.HIToolbox

/// Menu bar app: one item to start and stop the span, plus ⌃⌥⌘S to toggle it from anywhere.
/// The hotkey is also the way out if the screens ever stay black.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static var shared: AppDelegate!

    private let spanner = Spanner()
    private var statusItem: NSStatusItem!
    private var toggleItem: NSMenuItem!
    private var busy = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self

        let menu = NSMenu()
        toggleItem = menu.addItem(withTitle: "Start span", action: #selector(toggle), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Toggle anywhere: ⌃⌥⌘S", action: nil, keyEquivalent: "").isEnabled = false
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Span", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.menu = menu
        spanner.onStop = { [weak self] in self?.refresh() }
        refresh()
        registerHotKey()

        // Accessibility lets Span move your windows onto the wide display and back. Optional.
        let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(prompt)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard spanner.isRunning else { return .terminateNow }
        Task {
            await spanner.stop()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    @objc func toggle() {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false; refresh() }
            if spanner.isRunning {
                await spanner.stop()
                return
            }
            guard CGPreflightScreenCaptureAccess() else {
                CGRequestScreenCaptureAccess()
                alert("Span needs Screen Recording permission.\n\nAllow it in System Settings › Privacy & Security › Screen & System Audio Recording, then quit and reopen Span.")
                return
            }
            do {
                try await spanner.start()
            } catch {
                alert(error.localizedDescription)
            }
        }
    }

    private func refresh() {
        let on = spanner.isRunning
        statusItem.button?.image = NSImage(systemSymbolName: on ? "rectangle.split.2x1.fill" : "rectangle.split.2x1",
                                           accessibilityDescription: "Span")
        toggleItem.title = on ? "Stop span" : "Start span"
    }

    private func alert(_ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Span"
        alert.informativeText = text
        alert.runModal()
    }

    /// Carbon hotkeys work without any permission, which is why they are used here.
    private func registerHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            Task { @MainActor in AppDelegate.shared.toggle() }
            return noErr
        }, 1, &spec, nil, nil)

        var ref: EventHotKeyRef?
        let id = EventHotKeyID(signature: OSType(0x5350_414E), id: 1) // "SPAN"
        RegisterEventHotKey(UInt32(kVK_ANSI_S), UInt32(cmdKey | optionKey | controlKey), id,
                            GetApplicationEventTarget(), 0, &ref)
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
