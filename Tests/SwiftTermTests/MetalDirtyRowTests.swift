//
//  MetalDirtyRowTests.swift
//
//  Pins how the Metal renderer learns which rows to rebuild. It caches each
//  row's GPU data and rebuilds only the rows marked dirty, so a row whose
//  change goes unmarked is drawn from the cache: old text that stays on
//  screen until something else touches that row.
//

#if os(macOS) && canImport(MetalKit)
import XCTest
import AppKit
import Metal
@testable import SwiftTerm

final class MetalDirtyRowTests: XCTestCase {

    private func makeMetalView() throws -> TerminalView {
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("No Metal device")
        }
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        let window = NSWindow(
            contentRect: view.frame, styleMask: [.titled],
            backing: .buffered, defer: false)
        window.contentView?.addSubview(view)
        try view.setUseMetal(true)
        XCTAssertTrue(view.isUsingMetalRenderer)
        view.metalDirtyRange = nil
        return view
    }

    /// Two updates before one frame: both changes must be rebuilt. The range
    /// used to be assigned, so the first update's rows were lost — always the
    /// case for a hidden view, which draws no frames at all.
    func testUpdatesBeforeAFrameAccumulate() throws {
        let view = try makeMetalView()
        let terminal = view.getTerminal()

        // Two separate updates, neither touching the other's rows.
        terminal.updateRange(startLine: 1, endLine: 1)
        view.updateDisplay(notifyAccessibility: false)
        terminal.updateRange(startLine: 8, endLine: 8)
        view.updateDisplay(notifyAccessibility: false)

        let dirty = try XCTUnwrap(view.metalDirtyRange)
        let yDisp = terminal.displayBuffer.yDisp
        XCTAssertTrue(dirty.contains(yDisp + 1), "the first update's row must still be dirty")
        XCTAssertTrue(dirty.contains(yDisp + 8), "the second update's row must be dirty")
    }

    /// A host's `needsDisplay = true` (after revealing the view, or a colour
    /// change) must rebuild every visible row; `draw(_:)` returns at once
    /// under Metal, so it used to do nothing.
    func testNeedsDisplayRebuildsEveryVisibleRow() throws {
        let view = try makeMetalView()
        let buffer = view.getTerminal().displayBuffer

        view.needsDisplay = true

        let dirty = try XCTUnwrap(view.metalDirtyRange)
        XCTAssertEqual(dirty.lowerBound, buffer.yDisp)
        XCTAssertEqual(dirty.upperBound, min(buffer.lines.count - 1, buffer.yDisp + buffer.rows - 1))
    }

    /// Without Metal, `needsDisplay` marks no Metal rows.
    func testNeedsDisplayMarksNothingWithoutMetal() {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        view.needsDisplay = true
        XCTAssertNil(view.metalDirtyRange)
    }
}
#endif
