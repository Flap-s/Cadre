import AppKit
import XCTest
@testable import Cadre

final class OCRHelperTests: XCTestCase {
    /// The Cadre executable built next to this test bundle.
    private var cadre: URL {
        Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Cadre")
    }

    private func sample() -> CGImage {
        let ctx = CGContext(data: nil, width: 900, height: 160, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(NSColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: 900, height: 160))
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSAttributedString(string: "Cadre 1.0.8 is installed and published.",
                           attributes: [.font: NSFont.systemFont(ofSize: 30), .foregroundColor: NSColor(white: 0.75, alpha: 1)])
            .draw(at: CGPoint(x: 24, y: 60))
        NSGraphicsContext.current = nil
        return ctx.makeImage()!
    }

    /// The fallback used when the app's Neural Engine context has gone bad: a fresh Cadre process reads
    /// the image and exits without starting the menu bar app.
    func testFreshProcessReadsText() throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: cadre.path), "Cadre executable not built")
        let start = Date()
        let text = try OCRHelper.recognize(sample(), executable: cadre, timeout: 120)
        XCTAssertTrue(text.contains("installed and published"), text)
        XCTAssertLessThan(Date().timeIntervalSince(start), 60)
    }

    func testHelperThatNeverAnswersIsStopped() throws {
        // `sleep` stands in for a helper stuck waiting on macOS; it is renamed so the guard accepts it.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("helper-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fake = dir.appendingPathComponent("Cadre")
        try "#!/bin/sh\nsleep 30\n".write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        let start = Date()
        XCTAssertThrowsError(try OCRHelper.recognize(sample(), executable: fake, timeout: 2))
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
    }
}
