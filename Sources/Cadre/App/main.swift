import AppKit

// `Cadre --ocr-helper image.png` reads text in a fresh process and exits without any UI.
if OCRHelper.runIfRequested() { exit(0) }

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
