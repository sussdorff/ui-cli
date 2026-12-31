import AppKit

// Compile only with the production entry point. No enrollment, prompts or network.
struct UniFiApproval {
    @MainActor static func run() async {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 1, height: 1),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.alphaValue = 0
        let close = Timer(timeInterval: 0.05, repeats: false) { _ in
            MainActor.assumeIsolated { NSApp.stopModal() }
        }
        RunLoop.main.add(close, forMode: .modalPanel)
        app.runModal(for: window)
        window.orderOut(nil)
        try! await Task.sleep(for: .milliseconds(100))
        print("completed")
    }
}
