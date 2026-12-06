//
//  RowRenderCacheTests.swift
//
//  A row drawn from `RowRenderCache` must look exactly like one built fresh.
//  Two views get the same output and the same changes, one with the cache and
//  one without, and every step compares their pixels.
//

#if os(macOS)
import XCTest
import AppKit
@testable import SwiftTerm

final class RowRenderCacheTests: XCTestCase {

    private func makeView(cached: Bool) -> (TerminalView, NSWindow) {
        let frame = CGRect(x: 0, y: 0, width: 640, height: 320)
        let view = TerminalView(frame: frame)
        view.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        view.rowRenderCache.isEnabled = cached
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(view)
        addTeardownBlock { window.close() }
        // The caret is its own view; keep it out of the comparison.
        view.getTerminal().feed(text: "\u{1b}[?25l")
        return (view, window)
    }

    private func pixels(_ view: TerminalView) -> Data {
        view.updateDisplay(notifyAccessibility: false)
        let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: rep)
        return Data(bytes: rep.bitmapData!, count: rep.bytesPerRow * rep.pixelsHigh)
    }

    private func line(_ seed: Int) -> String {
        let words = ["alpha", "beta", "gamma", "delta", "func", "let", "return"]
        var s = ""
        for i in 0..<9 { s += "\u{1b}[38;5;\(40 + (seed + i) * 13 % 180)m\(words[(seed + i) % words.count]) " }
        return s + "\u{1b}[1;4m!\u{1b}[0m"
    }

    /// Applies `step` to both views and requires identical pixels.
    private func check(_ cached: TerminalView, _ fresh: TerminalView, _ what: String,
                       file: StaticString = #filePath, line: UInt = #line,
                       _ step: (TerminalView) -> Void) {
        step(cached)
        step(fresh)
        XCTAssertTrue(pixels(cached) == pixels(fresh), "\(what): the cached view draws differently",
                      file: file, line: line)
    }

    func testCachedRowsDrawLikeFreshOnes() {
        let (cached, _) = makeView(cached: true)
        let (fresh, _) = makeView(cached: false)
        let rows = cached.getTerminal().rows

        check(cached, fresh, "first screen") { v in
            for r in 0..<rows { v.getTerminal().feed(text: line(r) + (r < rows - 1 ? "\r\n" : "")) }
        }
        // Drawn again unchanged: every row comes from the cache.
        check(cached, fresh, "unchanged screen") { _ in }
        XCTAssertGreaterThan(cached.rowRenderCache.hits, 0)

        check(cached, fresh, "live area rewritten, one row changed") { v in
            var s = ""
            for r in (rows - 6)..<rows { s += "\u{1b}[\(r + 1);1H" + line(r == rows - 2 ? 999 : r) + "\u{1b}[K" }
            v.getTerminal().feed(text: s)
        }
        check(cached, fresh, "scrolled three lines") { v in
            v.getTerminal().feed(text: "\r\n" + line(50) + "\r\n" + line(51) + "\r\n" + line(52))
        }
        check(cached, fresh, "same text, other colour") { v in
            v.getTerminal().feed(text: "\u{1b}[1;1H\u{1b}[31m" + "alpha beta gamma" + "\u{1b}[0m")
        }
        check(cached, fresh, "colours changed") { v in
            v.nativeForegroundColor = .systemOrange
            v.nativeBackgroundColor = NSColor(calibratedWhite: 0.1, alpha: 1)
        }
        check(cached, fresh, "selection") { v in
            v.selection.setSelection(start: Position(col: 3, row: 2), end: Position(col: 20, row: 4))
        }
        check(cached, fresh, "selection cleared") { v in
            v.selection.selectNone()
        }
        check(cached, fresh, "font changed") { v in
            v.font = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        }
        check(cached, fresh, "block glyphs") { v in
            v.getTerminal().feed(text: "\u{1b}[2;1H\u{2580}\u{2584}\u{2588}\u{2500}\u{2502}\u{253C}")
        }
        check(cached, fresh, "block glyphs drawn by the font") { v in
            v.customBlockGlyphs = false
        }
        check(cached, fresh, "resized") { v in
            v.setFrameSize(NSSize(width: 520, height: 260))
        }
    }

    /// The cache stays near one screen of rows however much scrolls past.
    func testCacheStaysSmall() {
        let (view, _) = makeView(cached: true)
        let rows = view.getTerminal().rows
        for n in 0..<400 {
            view.getTerminal().feed(text: "\r\n" + line(n * 3))
            _ = pixels(view)
        }
        XCTAssertLessThanOrEqual(view.rowRenderCache.count, rows + view.rowRenderCache.spare)
    }
}
#endif
