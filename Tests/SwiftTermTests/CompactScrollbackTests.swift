//
//  CompactScrollbackTests.swift
//
//  A compact line (`BufferLine.compact`) must be indistinguishable from the
//  full one: every read gives the same cells, and every write that follows
//  leaves the same line. And a terminal storing its scrollback compactly
//  must hold exactly the buffer one storing it in full does.
//

import XCTest
@testable import SwiftTerm

final class CompactScrollbackTests: XCTestCase {

    private final class Delegate: TerminalDelegate {
        func send(source: Terminal, data: ArraySlice<UInt8>) {}
    }

    private struct Rand {
        var state: UInt64
        mutating func next(_ n: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(n))
        }
    }

    // MARK: Lines

    private func randomLine(cols: Int, rand: inout Rand) -> BufferLine {
        let line = BufferLine(cols: cols)
        let used = rand.next(cols + 1)
        for i in 0..<used {
            let attr = Attribute(fg: .ansi256(code: UInt8(rand.next(16))),
                                 bg: rand.next(4) == 0 ? .ansi256(code: 4) : .defaultColor,
                                 style: rand.next(5) == 0 ? .bold : .none)
            line[i] = CharData(attribute: attr, code: Int32(97 + rand.next(26)))
        }
        switch rand.next(5) {
        case 2:
            // A coloured bar that stops short, then plain blanks: blank cells
            // that differ only by colour.
            let bar = CharData(attribute: Attribute(fg: .defaultColor, bg: .ansi256(code: 5), style: .none))
            for i in used..<min(cols, used + 1 + rand.next(cols)) { line[i] = bar }
        case 0:
            // A coloured trailing run, as an erase with a background leaves.
            let bg = CharData(attribute: Attribute(fg: .defaultColor, bg: .ansi256(code: 2), style: .none))
            for i in used..<cols { line[i] = bg }
        case 1:
            // A visible run to the edge, like a box border (─────).
            let rule = CharData(attribute: CharData.defaultAttr, code: 0x2500)
            for i in used..<cols { line[i] = rule }
        default:
            break
        }
        return line
    }

    /// Same cell, comparing a link by its target: two terminals given the
    /// same link hold it under different atoms of the process-wide table.
    private func same(_ x: CharData, _ y: CharData) -> Bool {
        x.code == y.code && x.width == y.width && x.attribute == y.attribute
            && x.hasPayload == y.hasPayload && (x.getPayload() as? String) == (y.getPayload() as? String)
    }

    private func assertSame(_ a: BufferLine, _ b: BufferLine, _ what: String,
                            file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.count, b.count, what, file: file, line: line)
        for i in 0..<a.count where !same(a[i], b[i]) {
            XCTFail("\(what): cell \(i) differs", file: file, line: line)
            return
        }
        XCTAssertTrue(zip(a.getData(), b.getData()).allSatisfy { same($0, $1) }, what, file: file, line: line)
        XCTAssertEqual(a.getTrimmedLength(), b.getTrimmedLength(), what, file: file, line: line)
        XCTAssertEqual(a.hasAnyContent(), b.hasAnyContent(), what, file: file, line: line)
        XCTAssertEqual(a.translateToString(), b.translateToString(), what, file: file, line: line)
        XCTAssertEqual(a.translateToString(trimRight: true, skipNullCellsFollowingWide: true),
                       b.translateToString(trimRight: true, skipNullCellsFollowingWide: true), what, file: file, line: line)
        for i in stride(from: 0, to: a.count, by: 7) {
            XCTAssertEqual(a.getWidth(index: i), b.getWidth(index: i), what, file: file, line: line)
            XCTAssertEqual(a.hasContent(index: i), b.hasContent(index: i), what, file: file, line: line)
        }
        // Past the end clamps to the last cell either way.
        XCTAssertTrue(same(a[a.count + 3], b[b.count + 3]), what, file: file, line: line)
    }

    func testCompactLinesReadAndWriteLikeFullOnes() {
        var rand = Rand(state: 42)
        var compacted = 0
        for round in 0..<300 {
            let cols = 20 + rand.next(140)
            let full = randomLine(cols: cols, rand: &rand)
            let compact = BufferLine(from: full)
            compact.compact()
            if compact.isCompact { compacted += 1 }
            assertSame(compact, full, "round \(round) after compacting")
            // A copy of a compact line stays compact and equal.
            let copy = BufferLine(from: compact)
            assertSame(copy, full, "round \(round) copy of compact")

            // The same write to both leaves the same line.
            let fill = CharData(attribute: Attribute(fg: .ansi256(code: 9), bg: .defaultColor, style: .none), code: 120)
            let spot = rand.next(cols)
            let ops: [(BufferLine) -> Void] = [
                { $0[cols - 1] = fill },
                { $0[spot] = fill },
                { $0.insertCells(pos: 2, n: 3, rightMargin: cols - 1, fillData: fill) },
                { $0.deleteCells(pos: 1, n: 2, rightMargin: cols - 1, fillData: fill) },
                { $0.replaceCells(start: cols / 2, end: cols, fillData: fill) },
                { $0.resize(cols: cols + 10, fillData: fill) },
                { $0.resize(cols: max(1, cols / 3), fillData: fill) },
                { $0.fill(with: fill) },
                { $0.fill(with: fill, atCol: cols - 4, len: 4) },
                { $0.clear(with: Attribute(fg: .defaultColor, bg: .ansi256(code: 1), style: .none)) },
                { $0.copyFrom($0, srcCol: 0, dstCol: 3, len: cols - 3) },
                { $0.copyFrom(line: $0) },
            ]
            let pick = rand.next(ops.count)
            let a = BufferLine(from: compact)
            let b = BufferLine(from: full)
            ops[pick](a)
            ops[pick](b)
            assertSame(a, b, "round \(round) after op \(pick)")

            // Copying out of a compact line.
            let target = BufferLine(cols: cols)
            target.copyFrom(compact, srcCol: 0, dstCol: 0, len: cols)
            assertSame(target, full, "round \(round) copy out of compact")
            let whole = BufferLine(cols: 3)
            whole.copyFrom(line: compact)
            assertSame(whole, full, "round \(round) copyFrom(line:) of compact")
        }
        XCTAssertGreaterThan(compacted, 100, "most random lines have a trailing run to drop")
    }

    // MARK: Terminals

    private func makeTerminal(compact: Bool) -> Terminal {
        let terminal = Terminal(delegate: Delegate(), options: TerminalOptions(cols: 90, rows: 24, scrollback: 300))
        terminal.compactsScrollback = compact
        return terminal
    }

    /// Mixed output: colours, a background erase, wide characters, emoji,
    /// graphemes, tabs, links, overwrites and lines that wrap.
    private func output(lines: Int, seed: UInt64) -> String {
        var rand = Rand(state: seed)
        let words = ["alpha", "beta", "漢字", "🙂", "e\u{301}", "👩‍💻", "\t", "gamma", "─────"]
        var s = ""
        for n in 0..<lines {
            switch rand.next(6) {
            case 0: s += "\u{1b}[44m\u{1b}[K\u{1b}[0m"
            case 1: s += "\u{1b}]8;;https://example.com/\(n)\u{7}link\(n)\u{1b}]8;;\u{7} "
            case 2: s += "\u{1b}[\(1 + rand.next(20));\(1 + rand.next(60))Hover\u{1b}[24;1H"
            default: break
            }
            for _ in 0..<rand.next(30) {
                s += "\u{1b}[38;5;\(rand.next(256))m" + words[rand.next(words.count)] + " "
            }
            s += "\u{1b}[0m\r\n"
        }
        return s
    }

    private func assertSameBuffers(_ a: Terminal, _ b: Terminal, _ what: String,
                                   file: StaticString = #filePath, line: UInt = #line) {
        let la = a.buffer.lines, lb = b.buffer.lines
        XCTAssertEqual(la.count, lb.count, what, file: file, line: line)
        XCTAssertEqual(a.buffer.yBase, b.buffer.yBase, what, file: file, line: line)
        for i in 0..<min(la.count, lb.count) {
            XCTAssertEqual(la[i].isWrapped, lb[i].isWrapped, "\(what): line \(i) wrap", file: file, line: line)
            assertSame(la[i], lb[i], "\(what): line \(i)", file: file, line: line)
        }
        XCTAssertEqual(a.serializeState(), b.serializeState(), "\(what): serialized state", file: file, line: line)
    }

    func testCompactScrollbackHoldsTheSameBuffer() {
        let compact = makeTerminal(compact: true)
        let full = makeTerminal(compact: false)
        func feed(_ text: String) {
            compact.feed(text: text)
            full.feed(text: text)
        }

        feed(output(lines: 200, seed: 1))
        assertSameBuffers(compact, full, "scrollback filling")
        // Past the limit: the oldest (compact) lines are recycled.
        feed(output(lines: 600, seed: 2))
        assertSameBuffers(compact, full, "scrollback recycling")
        XCTAssertGreaterThan(compact.buffer.lines.count, 200)
        let compactLines = (0..<compact.buffer.yBase).filter { compact.buffer.lines[$0].isCompact }.count
        XCTAssertGreaterThan(compactLines, compact.buffer.yBase / 2, "scrollback lines are stored compactly")

        // Reflow both ways, and fewer rows (lines move between screen and scrollback).
        compact.resize(cols: 50, rows: 20)
        full.resize(cols: 50, rows: 20)
        assertSameBuffers(compact, full, "narrower")
        compact.resize(cols: 140, rows: 30)
        full.resize(cols: 140, rows: 30)
        assertSameBuffers(compact, full, "wider")
        // Reflow rebuilds every line at full width; scrollback is compacted again.
        let afterResize = (0..<compact.buffer.yBase).filter { compact.buffer.lines[$0].isCompact }.count
        XCTAssertGreaterThan(afterResize, compact.buffer.yBase / 2, "scrollback is compact again after a resize")

        // Writing again after lines came back onto the screen from scrollback.
        feed(output(lines: 120, seed: 3) + "\u{1b}[5;5Hoverwritten\u{1b}[2J\u{1b}[3J")
        assertSameBuffers(compact, full, "after clearing")
        feed(output(lines: 80, seed: 4))
        assertSameBuffers(compact, full, "more output")
    }

    /// What compacting saves on ordinary output.
    func testCompactScrollbackUsesLessMemory() {
        let compact = makeTerminal(compact: true)
        let full = makeTerminal(compact: false)
        let text = output(lines: 280, seed: 9)
        compact.feed(text: text)
        full.feed(text: text)
        func bytes(_ t: Terminal) -> Int {
            (0..<t.buffer.yBase).reduce(0) { $0 + t.buffer.lines[$1].storedBytes }
        }
        XCTAssertLessThan(Double(bytes(compact)), Double(bytes(full)) * 0.6,
                          "scrollback: \(bytes(compact)) bytes compact vs \(bytes(full)) full")
    }
}
