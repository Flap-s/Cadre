import AppKit
import XCTest
@testable import Cadre

final class TextRecognizerTests: XCTestCase {
    /// A tall Retina-like capture with normal-size UI text: a typical large OCR selection.
    private func render(lines: [String], width: Int, height: Int, fontSize: CGFloat, dark: Bool = false) -> CGImage {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor((dark ? NSColor(white: 0.12, alpha: 1) : NSColor.white).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize),
            .foregroundColor: dark ? NSColor(white: 0.85, alpha: 1) : NSColor.black,
        ]
        for (i, line) in lines.enumerated() {
            NSAttributedString(string: line, attributes: attrs)
                .draw(at: CGPoint(x: 40, y: CGFloat(height) - 60 - CGFloat(i) * fontSize * 1.8))
        }
        NSGraphicsContext.current = nil
        return ctx.makeImage()!
    }

    private let sample = [
        "Le rapport trimestriel est prêt à être envoyé.",
        "Merci de vérifier les chiffres avant vendredi.",
        "The quick brown fox jumps over the lazy dog.",
        "Contact: support@example.com — 01 23 45 67 89",
    ]

    private func assertRecognized(_ image: CGImage, file: StaticString = #filePath, line: UInt = #line) async throws {
        let text = try await TextRecognizer.recognize(image)
        for expected in ["rapport trimestriel", "vérifier les chiffres", "quick brown fox", "support@example.com"] {
            XCTAssertTrue(text.contains(expected), "missing \"\(expected)\" in:\n\(text)", file: file, line: line)
        }
    }

    func testSmallTextInTallSelection() async throws {
        // 26 px text (13 pt on Retina) in a 2400 px tall selection: below Vision's default 1/32 minimum height.
        try await assertRecognized(render(lines: sample, width: 1800, height: 2400, fontSize: 26))
    }

    func testLightTextOnDarkBackground() async throws {
        try await assertRecognized(render(lines: sample, width: 1800, height: 2400, fontSize: 26, dark: true))
    }

    func testNonRetinaSmallText() async throws {
        // 12 pt text on a 1x display.
        try await assertRecognized(render(lines: sample, width: 900, height: 1200, fontSize: 12))
    }

    func testLinesComeOutInReadingOrder() async throws {
        let text = try await TextRecognizer.recognize(render(lines: sample, width: 1800, height: 600, fontSize: 30))
        let lines = text.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 4, text)
        XCTAssertTrue(lines.first?.hasPrefix("Le rapport") == true, text)
        XCTAssertTrue(lines.last?.hasPrefix("Contact") == true, text)
    }

    /// Draws one line tightly cropped, like selecting a single line on screen.
    private func tightLine(_ text: String, fontSize: CGFloat, padding: CGFloat, minWidth: Int = 0) -> CGImage {
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: fontSize), .foregroundColor: NSColor.black]
        let str = NSAttributedString(string: text, attributes: attrs)
        let size = str.size()
        let w = max(minWidth, Int(size.width + padding * 2)), h = Int(size.height + padding * 2)
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        str.draw(at: CGPoint(x: padding, y: padding))
        NSGraphicsContext.current = nil
        return ctx.makeImage()!
    }

    func testTightSingleLineAt1x() async throws {
        let text = try await TextRecognizer.recognize(tightLine("Numéro de commande : FR-2026-00417", fontSize: 12, padding: 2))
        XCTAssertTrue(text.contains("FR-2026-00417"), text)
    }

    func testSingleWord() async throws {
        let text = try await TextRecognizer.recognize(tightLine("Paramètres", fontSize: 13, padding: 3))
        XCTAssertEqual(text, "Paramètres")
    }

    func testCodeIsNotAutocorrected() async throws {
        let text = try await TextRecognizer.recognize(tightLine("let userId = fetchUsr(id: 42)", fontSize: 26, padding: 10))
        XCTAssertTrue(text.contains("fetchUsr"), text)
    }

    func testTinyTextInFullScreen() async throws {
        // 10 px text on a full 1x screen (1440×900).
        let text = try await TextRecognizer.recognize(render(lines: sample, width: 1440, height: 900, fontSize: 10))
        XCTAssertTrue(text.contains("quick brown fox"), text)
    }

    // MARK: Large and unusual selections

    /// Numbered lines filling the image, light on dark like a dark-mode page.
    private func page(width: Int, height: Int, fontSize: CGFloat) -> (image: CGImage, lines: Int) {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(NSColor(srgbRed: 0.07, green: 0.07, blue: 0.09, alpha: 1).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: fontSize),
                                                    .foregroundColor: NSColor(white: 0.78, alpha: 1)]
        var y = CGFloat(height) - fontSize * 2, n = 0
        while y > fontSize {
            n += 1
            NSAttributedString(string: "Line \(n) of the Trakt API requirements and branding guidelines.", attributes: attrs)
                .draw(at: CGPoint(x: 40, y: y))
            y -= fontSize * 1.9
        }
        NSGraphicsContext.current = nil
        return (ctx.makeImage()!, n)
    }

    /// The reported failure: one line selected across a whole Retina screen used to be enlarged past
    /// Vision's 8192-pixel limit.
    func testFullWidthRetinaLine() async throws {
        let text = try await TextRecognizer.recognize(tightLine(
            "to the Trakt API requirements, including the branding and usage guidelines, which apply to every app.",
            fontSize: 26, padding: 6, minWidth: 3456))
        XCTAssertTrue(text.contains("Trakt API requirements"), text)
    }

    func testFiveKScreen() async throws {
        let (image, count) = page(width: 5120, height: 2880, fontSize: 26)
        let lines = try await TextRecognizer.recognize(image).split(separator: "\n")
        XCTAssertGreaterThan(lines.count, count * 8 / 10, "only \(lines.count) of \(count) lines")
    }

    func testTallScrollingCaptureReadsEveryLineOnceInOrder() async throws {
        let (image, count) = page(width: 2000, height: 20000, fontSize: 26)
        let lines = try await TextRecognizer.recognize(image).split(separator: "\n").map(String.init)
        let numbers = lines.compactMap { line -> Int? in
            guard let range = line.range(of: #"Line (\d+)"#, options: .regularExpression) else { return nil }
            return Int(line[range].dropFirst(5))
        }
        XCTAssertGreaterThan(numbers.count, count * 9 / 10, "only \(numbers.count) of \(count) lines")
        XCTAssertEqual(numbers, numbers.sorted(), "lines out of order")
        XCTAssertEqual(Set(numbers).count, numbers.count, "duplicated lines at band edges")
    }

    func testTilesStaySmallAndOwnEachPixelOnce() {
        for length in [100, 1024, 1025, 3456, 5120, 20000] {
            let spans = TextRecognizer.spans(length)
            XCTAssertEqual(spans.first?.start, 0)
            XCTAssertEqual(spans.last.map { $0.start + $0.length }, length)
            for span in spans { XCTAssertLessThanOrEqual(span.length, TextRecognizer.tileSize) }
            for x in stride(from: 0, to: length, by: 5) {
                XCTAssertEqual(spans.filter { $0.owned.contains(CGFloat(x)) }.count, 1, "pixel \(x) of \(length)")
            }
        }
    }

    /// Short selections are enlarged without exploding in size.
    func testPreparedImagesStayBounded() {
        for (w, h) in [(4, 4), (3456, 40), (6016, 30), (80, 6000), (12000, 200)] {
            let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            let prepared = TextRecognizer.prepare(ctx.makeImage()!)
            XCTAssertLessThanOrEqual(prepared.width, TextRecognizer.maxPreparedWidth + 2000, "\(w)x\(h)")
        }
    }

    /// The Neural Engine fails every read once an app has been open across sleep ("e5rtError … 13")
    /// and makes the first read wait close to a minute after each update: it comes last.
    func testGPUFirstNeuralEngineLast() {
        XCTAssertEqual(TextRecognizer.engines.first, .gpu)
        XCTAssertEqual(TextRecognizer.Engine.allCases.last, .neuralEngine)
    }
}
