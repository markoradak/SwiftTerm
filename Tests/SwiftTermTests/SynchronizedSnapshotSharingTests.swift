//
//  SynchronizedSnapshotSharingTests.swift
//
//  A synchronized-output snapshot shares the scrollback's lines instead of
//  copying them (`Terminal.snapshotBuffer`). The display must still show the
//  scrollback as it was when the frame began, even when full scrollback
//  recycles its oldest line during the frame, and the buffer must end up
//  exactly as without synchronized output.
//

import XCTest
@testable import SwiftTerm

final class SynchronizedSnapshotSharingTests: XCTestCase {

    private final class Delegate: TerminalDelegate {
        func send(source: Terminal, data: ArraySlice<UInt8>) {}
    }

    private func text(_ buffer: Buffer) -> [String] {
        (0..<buffer.lines.count).map { buffer.lines[$0].translateToString(trimRight: true) }
    }

    func testTheSnapshotKeepsTheScrollbackItStartedWith() {
        let terminal = Terminal(delegate: Delegate(), options: TerminalOptions(cols: 40, rows: 6, scrollback: 20))
        var fill = ""
        for i in 0..<60 { fill += "old \(i)\r\n" }
        terminal.feed(text: fill)
        XCTAssertTrue(terminal.buffer.lines.isFull, "scrollback is full, so new lines recycle the oldest")
        let before = text(terminal.buffer)

        // A frame that scrolls ten lines while it is open.
        terminal.feed(text: "\u{1b}[?2026h")
        let shown = terminal.displayBuffer
        XCTAssertTrue(shown.lines[0] === terminal.buffer.lines[0], "scrollback lines are shared, not copied")
        XCTAssertFalse(shown.lines[shown.yBase] === terminal.buffer.lines[terminal.buffer.yBase], "screen lines are copied")
        var frame = ""
        for i in 0..<10 { frame += "new \(i)\r\n" }
        terminal.feed(text: frame)
        XCTAssertEqual(text(terminal.displayBuffer), before, "the display still shows the buffer as the frame began")
        terminal.feed(text: "\u{1b}[?2026l")

        let reference = Terminal(delegate: Delegate(), options: TerminalOptions(cols: 40, rows: 6, scrollback: 20))
        reference.feed(text: fill + frame)
        XCTAssertEqual(text(terminal.buffer), text(reference.buffer))
        XCTAssertEqual(text(terminal.displayBuffer), text(reference.buffer))
    }

    /// Mixed output in many short synchronized frames ends as the same buffer
    /// as the output alone.
    func testFramesEndAsTheSameBuffer() {
        let synced = Terminal(delegate: Delegate(), options: TerminalOptions(cols: 50, rows: 10, scrollback: 40))
        let plain = Terminal(delegate: Delegate(), options: TerminalOptions(cols: 50, rows: 10, scrollback: 40))
        var all = ""
        for f in 0..<200 {
            var frame = ""
            for k in 0..<(f % 4) { frame += "\u{1b}[3\(k)mline \(f).\(k)\u{1b}[0m\r\n" }
            frame += "\u{1b}[\(1 + f % 10);\(1 + f % 30)Hlive \(f)\u{1b}[K\u{1b}[10;1H"
            synced.feed(text: "\u{1b}[?2026h" + frame + "\u{1b}[?2026l")
            plain.feed(text: frame)
            all += frame
        }
        XCTAssertEqual(text(synced.buffer), text(plain.buffer))
        XCTAssertEqual(synced.buffer.yBase, plain.buffer.yBase)
    }
}
