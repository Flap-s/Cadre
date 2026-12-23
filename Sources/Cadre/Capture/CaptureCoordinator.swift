import AppKit
import CoreML
import Vision

/// Orchestrates every capture mode and what happens after a capture.
@MainActor
final class CaptureCoordinator {
    static let shared = CaptureCoordinator()

    private var previousArea: (displayID: CGDirectDisplayID, rect: CGRect)?

    // MARK: Modes

    func captureArea() {
        withOverlay(.area) { await self.screenshot($0) }
    }

    func captureWindow() {
        withOverlay(.window) { await self.screenshot($0) }
    }

    func allInOne() {
        withOverlay(.allInOne) { sel in
            switch sel.action {
            case .screenshot: await self.screenshot(sel)
            case .pin: await self.pin(sel)
            case .text: await self.recognizeText(sel)
            case .scrolling: ScrollingCaptureSession.start(screen: sel.screen, rect: sel.localRect)
            case .recordVideo: await ScreenRecorder.shared.start(selection: sel, gif: false)
            case .recordGIF: await ScreenRecorder.shared.start(selection: sel, gif: true)
            }
        }
    }

    func captureFullscreen() {
        let screen = NSScreen.withMouse()
        Task {
            guard await ensureReady() else { return }
            await withHiddenIcons {
                do {
                    let captured = try await ScreenCapturer.captureScreen(screen, showCursor: Prefs.captureCursor)
                    self.deliver(captured)
                } catch {
                    HUD.error(error.localizedDescription)
                }
            }
        }
    }

    func capturePreviousArea() {
        guard let previous = previousArea, let screen = NSScreen.with(displayID: previous.displayID) else {
            captureArea()
            return
        }
        Task {
            guard await ensureReady() else { return }
            await withHiddenIcons {
                do {
                    let captured = try await ScreenCapturer.captureScreen(screen, rect: previous.rect, showCursor: Prefs.captureCursor)
                    self.deliver(captured)
                } catch {
                    HUD.error(error.localizedDescription)
                }
            }
        }
    }

    func selfTimer() {
        withOverlay(.area) { sel in
            await Countdown.run(seconds: Prefs.selfTimerSeconds, on: sel.screen,
                                centeredIn: sel.isFullscreen ? nil : sel.globalRect)
            var live = sel
            live.frozenImage = nil
            await self.screenshot(live, forceLive: true)
        }
    }

    func scrollingCapture() {
        withOverlay(.area) { sel in
            ScrollingCaptureSession.start(screen: sel.screen, rect: sel.localRect)
        }
    }

    func captureText() {
        withOverlay(.area) { await self.recognizeText($0) }
    }

    func captureAndPin() {
        withOverlay(.area) { await self.pin($0) }
    }

    func record(gif: Bool) {
        if ScreenRecorder.shared.isActive {
            Task { await ScreenRecorder.shared.stop() }
            return
        }
        withOverlay(.area, keepIconsHidden: true) { sel in
            await ScreenRecorder.shared.start(selection: sel, gif: gif)
        }
    }

    func annotateClipboard() {
        guard let (image, scale) = Clipboard.image() else {
            HUD.error("No image on the clipboard")
            return
        }
        AnnotationEditorController.open(CaptureItem(image: image, scale: scale))
    }

    // MARK: Plumbing

    private func ensureReady() async -> Bool {
        guard !OverlaySession.isActive, !ScrollingCaptureSession.isActive else { return false }
        return await Permissions.ensureScreenRecording()
    }

    private func withHiddenIcons(_ body: () async -> Void) async {
        let hide = Prefs.hideDesktopIconsWhileCapturing && !DesktopIconsHider.shared.isHidden
        if hide { await DesktopIconsHider.shared.hide() }
        await body()
        if hide { DesktopIconsHider.shared.show() }
    }

    private func withOverlay(_ mode: OverlayMode, keepIconsHidden: Bool = false,
                             _ body: @escaping (OverlaySelection) async -> Void) {
        Task {
            guard await ensureReady() else { return }
            let hide = Prefs.hideDesktopIconsWhileCapturing && !DesktopIconsHider.shared.isHidden
            if hide { await DesktopIconsHider.shared.hide() }
            OverlaySession.begin(mode: mode) { selection in
                Task {
                    if let selection { await body(selection) }
                    if hide && !keepIconsHidden { DesktopIconsHider.shared.show() }
                }
            }
        }
    }

    private func grab(_ sel: OverlaySelection, forceLive: Bool = false) async -> Captured? {
        do {
            if let windowID = sel.windowID {
                return try await ScreenCapturer.captureWindow(windowID, shadow: Prefs.windowShadow)
            }
            if Prefs.freezeScreen, !forceLive, let frozen = sel.croppedFrozen() {
                return frozen
            }
            return try await ScreenCapturer.captureScreen(sel.screen, rect: sel.isFullscreen ? nil : sel.localRect,
                                                          showCursor: Prefs.captureCursor)
        } catch {
            HUD.error(error.localizedDescription)
            return nil
        }
    }

    private func screenshot(_ sel: OverlaySelection, forceLive: Bool = false) async {
        if sel.windowID == nil { previousArea = (sel.screen.displayID, sel.localRect) }
        guard let captured = await grab(sel, forceLive: forceLive) else { return }
        deliver(captured)
    }

    private func pin(_ sel: OverlaySelection) async {
        guard let captured = await grab(sel) else { return }
        Sound.capture()
        PinManager.shared.pin(image: captured.image, scale: captured.scale,
                              frame: sel.windowID == nil ? sel.globalRect : nil)
    }

    private func recognizeText(_ sel: OverlaySelection) async {
        guard let captured = await grab(sel) else { return }
        // Stays up until the result replaces it; the first read after launch can take a while.
        HUD.show("Recognizing text…", symbol: "text.viewfinder", duration: 180)
        do {
            let text = try await TextRecognizer.recognize(captured.image)
            if text.isEmpty {
                HUD.error("No text found")
            } else {
                Clipboard.copy(text: text)
                Sound.done()
                HUD.show("Text copied", symbol: "text.viewfinder")
            }
        } catch {
            HUD.error(error.localizedDescription)
        }
    }

    /// Post-capture pipeline: sound → history → save / copy → Quick Access Overlay or editor.
    func deliver(_ captured: Captured, prefix: String = "Screenshot") {
        Sound.capture()
        var image = captured.image, scale = captured.scale
        if Prefs.downscaleRetina, scale > 1, let small = image.resized(by: 1 / scale) {
            image = small
            scale = 1
        }
        let item = CaptureItem(image: image, scale: scale, prefix: prefix)
        if Prefs.afterCaptureSave { item.save() }
        if Prefs.afterCaptureCopy {
            item.copyToPasteboard()
            if Prefs.afterCaptureShowOverlay && !Prefs.afterCaptureOpenEditor && Prefs.closeOverlayAfterPaste {
                PasteWatcher.shared.watch(item)
            }
        }
        if Prefs.afterCaptureOpenEditor {
            AnnotationEditorController.open(item)
        } else if Prefs.afterCaptureShowOverlay {
            QuickAccessManager.shared.show(item)
        } else if !Prefs.afterCaptureSave && !Prefs.afterCaptureCopy {
            QuickAccessManager.shared.show(item)
        }
    }

    func deliverVideo(at url: URL) {
        Sound.done()
        let item = CaptureItem(videoAt: url, temporary: true)
        if Prefs.afterCaptureSave { item.save() }
        if Prefs.afterCaptureCopy { item.copyToPasteboard() }
        QuickAccessManager.shared.show(item)
    }
}

enum TextRecognitionError: LocalizedError {
    case unreadable

    var errorDescription: String? { "Couldn't read text in this selection." }
}

enum TextRecognizer {
    /// Past about 1,700 pixels of width Vision becomes erratic: the same page reads fully with 24 px text
    /// and not at all with 26 px. Up to 1,024 pixels it reads even 10 px text, so images are read in
    /// tiles of this size.
    static let tileSize = 1024
    /// Tiles overlap by this much, so every word up to this wide is whole in at least one tile.
    static let tileOverlap = 320
    /// Short selections are enlarged, but never past this width.
    static let maxPreparedWidth = 12_000
    /// Tiles read at the same time.
    static let maxParallelTiles = 4

    /// Where Vision runs the text model. The Neural Engine compiles the model first (close to a minute
    /// after each Cadre update) and, in an app left open across sleep, starts failing every read with
    /// "e5rtError … 13". The GPU and CPU read just as fast without either problem, so they come first.
    enum Engine: CaseIterable {
        case gpu, cpu, neuralEngine
    }

    private static let engineLock = NSLock()
    /// The first engine to try; moves down the list when one fails, for the rest of the session.
    private static var firstEngine = 0

    static var engines: [Engine] {
        let first = engineLock.withLock { firstEngine }
        return Array(Engine.allCases[first...])
    }

    private static func engineFailed(_ engine: Engine) {
        engineLock.withLock {
            if let i = Engine.allCases.firstIndex(of: engine), i == firstEngine, i < Engine.allCases.count - 1 {
                firstEngine = i + 1
            }
        }
    }

    /// A recognized word (or line), in image pixels with a top-left origin.
    struct Line {
        var rect: CGRect
        var text: String
    }

    /// Recognized text in reading order (one line per row of text) plus any QR / barcode payloads.
    static func recognize(_ image: CGImage) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            do {
                return try recognizeInProcess(image, timeout: inProcessTimeout)
            } catch {
                // A Cadre left open across sleep keeps a Neural Engine context that fails every read
                // ("e5rtError … 13"); a fresh process gets a new one.
                OCRLog.write("in-process read of \(image.width)x\(image.height) failed: \(error); retrying in a fresh process")
                do {
                    return try OCRHelper.recognize(image)
                } catch {
                    OCRLog.write("fresh-process read failed: \(error)")
                    throw TextRecognitionError.unreadable
                }
            }
        }.value
    }

    /// How long to wait for a read in the app before handing it to a fresh process.
    static let inProcessTimeout: TimeInterval = 20

    /// Reads in this process, retrying with Vision's defaults once. Gives up after `timeout`.
    static func recognizeInProcess(_ image: CGImage, timeout: TimeInterval? = nil) throws -> String {
        let work = {
            do {
                return try read(prepare(image), tuned: true)
            } catch {
                OCRLog.write("read of \(image.width)x\(image.height) failed: \(error)")
                return try read(image, tuned: false)
            }
        }
        guard let timeout else { return try work() }
        var result: Result<String, Error>?
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            result = Result { try work() }
            done.signal()
        }
        guard done.wait(timeout: .now() + timeout) == .success, let result else {
            throw UpdateError.message("no answer after \(Int(timeout)) s")
        }
        return try result.get()
    }

    /// Prepares macOS's text model at launch, so the first capture doesn't wait for it. Not at background
    /// priority: macOS then defers compiling the model for minutes (6.6 min measured on battery), and
    /// captures made meanwhile wait behind it.
    static func warmUp() {
        Task.detached(priority: .userInitiated) {
            let ctx = CGContext(data: nil, width: 320, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            ctx?.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx?.fill(CGRect(x: 0, y: 0, width: 320, height: 64))
            guard let image = ctx?.makeImage() else { return }
            let start = Date()
            do {
                try VNImageRequestHandler(cgImage: image).perform([request(tuned: true, height: 64, engine: engines[0])])
                OCRLog.write(String(format: "warm-up done in %.1fs", Date().timeIntervalSince(start)))
            } catch {
                OCRLog.write("warm-up failed: \(error)")
            }
        }
    }

    private static func read(_ image: CGImage, tuned: Bool) throws -> String {
        let tiles = tiles(width: image.width, height: image.height)
        var words = [[Line]?](repeating: nil, count: tiles.count)
        var failures: [Int: Error] = [:]
        let lock = NSLock()
        for batch in stride(from: 0, to: tiles.count, by: maxParallelTiles) {
            let indices = Array(batch..<min(batch + maxParallelTiles, tiles.count))
            DispatchQueue.concurrentPerform(iterations: indices.count) { k in
                let i = indices[k]
                do {
                    let found = try readTile(tiles[i], of: image, tuned: tuned)
                    lock.withLock { words[i] = found }
                } catch {
                    lock.withLock { failures[i] = error }
                }
            }
        }
        // A tile that failed is read once more on its own; if it still fails, keep the rest.
        for (i, error) in failures.sorted(by: { $0.key < $1.key }) {
            OCRLog.write("tile \(i + 1)/\(tiles.count) of \(image.width)x\(image.height) failed (tuned: \(tuned)): \(error)")
            words[i] = try? readTile(tiles[i], of: image, tuned: tuned)
        }
        let read = words.compactMap { $0 }
        if read.isEmpty, let error = failures.values.first { throw error }

        var result = readingOrder(read.flatMap { $0 })
        for payload in barcodes(in: image) where !result.contains(payload) { result.append(payload) }
        return result.joined(separator: "\n")
    }

    /// The words whose center this tile owns, so each word is kept exactly once.
    private static func readTile(_ tile: Tile, of image: CGImage, tuned: Bool) throws -> [Line] {
        guard let crop = image.cropping(to: tile.rect) else { return [] }
        var request: VNRecognizeTextRequest!
        var lastError: Error?
        for engine in engines {
            request = Self.request(tuned: tuned, height: crop.height, engine: engine)
            do {
                try VNImageRequestHandler(cgImage: crop).perform([request])
                lastError = nil
                break
            } catch {
                OCRLog.write("\(engine) failed: \(error)")
                engineFailed(engine)
                lastError = error
            }
        }
        if let lastError { throw lastError }
        let w = CGFloat(crop.width), h = CGFloat(crop.height)
        var found: [Line] = []
        for observation in request.results ?? [] {
            guard let candidate = observation.topCandidates(1).first else { continue }
            for range in wordRanges(candidate.string) {
                guard let b = (try? candidate.boundingBox(for: range))?.boundingBox else { continue }
                let rect = CGRect(x: tile.rect.minX + b.minX * w, y: tile.rect.minY + (1 - b.maxY) * h,
                                  width: b.width * w, height: b.height * h)
                if tile.owns(rect.center) { found.append(Line(rect: rect, text: String(candidate.string[range]))) }
            }
        }
        return found
    }

    private static func wordRanges(_ string: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var start: String.Index?
        var i = string.startIndex
        while i < string.endIndex {
            if string[i].isWhitespace {
                if let s = start { ranges.append(s..<i); start = nil }
            } else if start == nil {
                start = i
            }
            i = string.index(after: i)
        }
        if let s = start { ranges.append(s..<string.endIndex) }
        return ranges
    }

    private static func barcodes(in image: CGImage) -> [String] {
        guard image.width <= 8192, image.height <= 8192 else { return [] }
        let request = VNDetectBarcodesRequest()
        try? VNImageRequestHandler(cgImage: image).perform([request])
        var payloads: [String] = []
        for payload in (request.results ?? []).compactMap(\.payloadStringValue) where !payloads.contains(payload) {
            payloads.append(payload)
        }
        return payloads
    }

    private static func request(tuned: Bool, height: Int, engine: Engine) -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        if let stages = try? request.supportedComputeStageDevices {
            for (stage, devices) in stages {
                let device = devices.first { device in
                    switch (device, engine) {
                    case (.gpu, .gpu), (.cpu, .cpu), (.neuralEngine, .neuralEngine): return true
                    default: return false
                    }
                }
                if let device { request.setComputeDevice(device, for: stage) }
            }
        }
        guard tuned else {
            request.automaticallyDetectsLanguage = true
            return request
        }
        // Auto-detection guesses wrong on short selections (e.g. drops French accents), so use
        // the user's own languages, then English.
        request.automaticallyDetectsLanguage = false
        request.recognitionLanguages = languages(supported: (try? request.supportedRecognitionLanguages()) ?? [])
        // The default ignores text shorter than 1/32 of the image height.
        request.minimumTextHeight = min(1, 6 / Float(max(height, 1)))
        return request
    }

    /// Preferred system languages Vision supports, then English.
    static func languages(supported: [String]) -> [String] {
        var result: [String] = []
        for preferred in Locale.preferredLanguages + ["en-US"] {
            let code = preferred.split(separator: "-").first.map(String.init) ?? preferred
            if let match = supported.first(where: { $0 == preferred }) ?? supported.first(where: { $0.hasPrefix(code) }),
               !result.contains(match) {
                result.append(match)
            }
        }
        return result.isEmpty ? ["en-US"] : result
    }

    /// Short crops (a single line, a word) are recognized far better when enlarged and given a margin.
    static func prepare(_ image: CGImage) -> CGImage {
        guard image.height < 240 else { return image }
        let wanted: CGFloat = image.height < 60 ? 3 : 2
        let factor = max(1, min(wanted, CGFloat(maxPreparedWidth) / CGFloat(image.width)))
        let pad = CGFloat(max(12, image.height / 2)) * factor
        let w = Int(CGFloat(image.width) * factor + pad * 2), h = Int(CGFloat(image.height) * factor + pad * 2)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return image }
        ctx.setFillColor(cornerColor(of: image))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: pad, y: pad, width: CGFloat(image.width) * factor, height: CGFloat(image.height) * factor))
        return ctx.makeImage() ?? image
    }

    /// A piece of the image read on its own, and the part of it whose words it keeps.
    struct Tile {
        let rect: CGRect
        let ownedX: Range<CGFloat>
        let ownedY: Range<CGFloat>

        func owns(_ p: CGPoint) -> Bool { ownedX.contains(p.x) && ownedY.contains(p.y) }
    }

    static func tiles(width: Int, height: Int) -> [Tile] {
        let columns = spans(width), rows = spans(height)
        return rows.flatMap { row in
            columns.map { column in
                Tile(rect: CGRect(x: column.start, y: row.start, width: column.length, height: row.length),
                     ownedX: column.owned, ownedY: row.owned)
            }
        }
    }

    /// Overlapping spans covering `0..<length`; their owned ranges split it without gaps or overlap.
    static func spans(_ length: Int) -> [(start: Int, length: Int, owned: Range<CGFloat>)] {
        guard length > tileSize else { return [(0, length, -.infinity ..< .infinity)] }
        var result: [(start: Int, length: Int, owned: Range<CGFloat>)] = []
        let half = CGFloat(tileOverlap) / 2
        var start = 0
        while true {
            let isLast = start + tileSize >= length
            let size = isLast ? length - start : tileSize
            result.append((start, size, (result.isEmpty ? -.infinity : CGFloat(start) + half)
                ..< (isLast ? .infinity : CGFloat(start + size) - half)))
            if isLast { break }
            start += tileSize - tileOverlap
        }
        return result
    }

    /// Background color guess for the margin: the top-left pixel.
    private static func cornerColor(of image: CGImage) -> CGColor {
        var px = [UInt8](repeating: 255, count: 4)
        if let ctx = CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                               space: CGColorSpace(name: CGColorSpace.sRGB)!,
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
            ctx.draw(image, in: CGRect(x: 0, y: -(image.height - 1), width: image.width, height: image.height))
        }
        return CGColor(srgbRed: CGFloat(px[0]) / 255, green: CGFloat(px[1]) / 255, blue: CGFloat(px[2]) / 255, alpha: 1)
    }

    /// Groups words into rows (top to bottom), each row read left to right.
    static func readingOrder(_ words: [Line]) -> [String] {
        var rows: [[Line]] = []
        for word in words.sorted(by: { $0.rect.midY < $1.rect.midY }) {
            if let row = rows.last {
                let midY = row.map(\.rect.midY).reduce(0, +) / CGFloat(row.count)
                let height = row.map(\.rect.height).reduce(0, +) / CGFloat(row.count)
                if abs(word.rect.midY - midY) < (height + word.rect.height) / 4 {
                    rows[rows.count - 1].append(word)
                    continue
                }
            }
            rows.append([word])
        }
        return rows.map { $0.sorted { $0.rect.minX < $1.rect.minX }.map(\.text).joined(separator: " ") }
    }
}

/// Appends OCR problems to ~/Library/Logs/Cadre/ocr.log, to diagnose failures seen on real screens.
enum OCRLog {
    private static let queue = DispatchQueue(label: "cadre.ocr-log")
    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Cadre/ocr.log")

    static func write(_ message: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        queue.async {
            let fm = FileManager.default
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(Data(line.utf8))
                try? handle.close()
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
    }
}

/// Reads text in a short-lived copy of Cadre (`Cadre --ocr-helper image.png`), which gets a fresh
/// Neural Engine context when the app's own one has gone bad.
enum OCRHelper {
    static let flag = "--ocr-helper"

    /// In the helper process: reads the image named on the command line, prints the text and exits.
    /// Returns false (and does nothing) when Cadre was launched normally.
    static func runIfRequested() -> Bool {
        let args = CommandLine.arguments
        guard args.count >= 3, args[1] == flag else { return false }
        guard let loaded = CGImage.load(from: URL(fileURLWithPath: args[2])) else {
            FileHandle.standardError.write(Data("cannot read image".utf8))
            exit(2)
        }
        do {
            let text = try TextRecognizer.recognizeInProcess(loaded.image)
            FileHandle.standardOutput.write(Data(text.utf8))
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("\(error)".utf8))
            exit(1)
        }
    }

    /// In the app: reads `image` in a fresh process.
    static func recognize(_ image: CGImage, executable: URL? = Bundle.main.executableURL,
                          timeout: TimeInterval = 90) throws -> String {
        guard let executable, executable.lastPathComponent == "Cadre" else {
            throw UpdateError.message("no Cadre executable to run")
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("cadre-ocr-\(UUID().uuidString).png")
        guard let data = image.encoded(as: .png, scale: 1) else { throw UpdateError.message("cannot encode image") }
        try data.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let process = Process()
        process.executableURL = executable
        process.arguments = [flag, file.path]
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()

        // Read while it runs, so a long result can't fill the pipe and stall the helper.
        var output = Data(), errors = Data()
        let reading = DispatchGroup()
        DispatchQueue.global().async(group: reading) { output = out.fileHandleForReading.readDataToEndOfFile() }
        DispatchQueue.global().async(group: reading) { errors = err.fileHandleForReading.readDataToEndOfFile() }

        guard finished.wait(timeout: .now() + timeout) == .success else {
            process.terminate()
            throw UpdateError.message("helper gave no answer after \(Int(timeout)) s")
        }
        reading.wait()
        guard process.terminationStatus == 0 else {
            throw UpdateError.message(String(decoding: errors, as: UTF8.self))
        }
        return String(decoding: output, as: UTF8.self)
    }
}
