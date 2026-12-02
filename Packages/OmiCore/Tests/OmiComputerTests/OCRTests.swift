import AppKit
import Foundation
import Testing
@testable import OmiComputer

@Suite struct OCRTests {
    /// A white PNG with two lines of black text.
    static func png(_ lines: [String]) -> Data {
        let size = NSSize(width: 900, height: 240)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.white.setFill()
            rect.fill()
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 40), .foregroundColor: NSColor.black]
            for (i, line) in lines.enumerated() {
                (line as NSString).draw(at: NSPoint(x: 30, y: rect.height - 80 - CGFloat(i) * 80), withAttributes: attrs)
            }
            return true
        }
        let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
        return rep.representation(using: .png, properties: [:])!
    }

    @Test func readsLinesTopToBottom() async {
        let lines = await OCR.lines(in: Self.png(["Invoice total 4500", "Due on 12 December"]))
        #expect(lines.count == 2)
        #expect(lines.first?.contains("4500") == true)
        #expect(lines.last?.contains("December") == true)
    }

    @Test func garbageGivesNothing() async {
        #expect(await OCR.lines(in: Data([1, 2, 3])).isEmpty)
    }
}
