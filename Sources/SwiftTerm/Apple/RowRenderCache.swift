//
//  RowRenderCache.swift
//
//  Turning a row into CoreText lines (`buildAttributedString` +
//  `prepareSegments`) is most of what the CPU renderer spends drawing — about
//  60% in a profile of agent output, against ~16% for drawing the glyphs. And
//  most rows it draws are rows it has already built: an agent TUI rewrites its
//  whole live area for every change, and scrolling moves unchanged lines to a
//  new place. This keeps the built lines of recently drawn rows, keyed by what
//  is in the row, so an unchanged row is only drawn again.
//
//  The key is the row's cells byte for byte. Equal bytes are equal cells, so a
//  hit can't be wrong; unequal bytes for equal cells (padding) only cost a
//  miss. What else a row's look depends on is either in `State` or makes the
//  row skip the cache (a selection, a hovered link, images), and the cache is
//  emptied wherever the view drops its attribute cache (fonts, colours).
//

#if os(macOS) || os(iOS) || os(visionOS)
import Foundation
import CoreText

final class RowRenderCache {
    /// What a row's look depends on besides its cells.
    struct State: Equatable {
        var cols: Int
        var customBlockGlyphs: Bool
        var linkMode: UInt8
        var commandActive: Bool
    }

    struct Entry {
        let cells: [UInt8]
        let state: State
        let lineInfo: ViewLineInfo
        let prepared: [(segment: ViewLineSegment, ctLine: CTLine, runs: [TerminalView.PreparedRun])]
        var lastUse: UInt64
    }

    /// Off builds every row (for tests comparing the two).
    var isEnabled = true
    private var entries: [UInt64: Entry] = [:]
    private var draw: UInt64 = 0
    /// Rows kept beyond those of the last draw.
    let spare = 16
    private(set) var hits = 0
    private(set) var misses = 0

    func beginDraw () {
        draw &+= 1
    }

    /// Past `rows` plus some spare, keeps only the rows this draw used: the
    /// next draw reuses what this one drew (scrolled up, or the same live
    /// area rewritten), so older rows are rarely worth their memory.
    func endDraw (rows: Int) {
        guard entries.count > rows + spare else { return }
        let current = draw
        entries = entries.filter { $0.value.lastUse == current }
    }

    func removeAll () {
        entries.removeAll(keepingCapacity: true)
    }

    var count: Int { entries.count }

    /// The built row for these cells, building it with `build` on a miss.
    func lookup (cells: UnsafeRawBufferPointer, state: State,
                 build: () -> (ViewLineInfo, [(segment: ViewLineSegment, ctLine: CTLine, runs: [TerminalView.PreparedRun])]))
        -> (ViewLineInfo, [(segment: ViewLineSegment, ctLine: CTLine, runs: [TerminalView.PreparedRun])])
    {
        guard isEnabled else { return build() }
        let key = RowRenderCache.hash(cells, state: state)
        if var entry = entries[key], entry.state == state, entry.cells.count == cells.count,
           entry.cells.withUnsafeBytes({ memcmp($0.baseAddress!, cells.baseAddress!, cells.count) == 0 }) {
            entry.lastUse = draw
            entries[key] = entry
            hits += 1
            return (entry.lineInfo, entry.prepared)
        }
        misses += 1
        let built = build()
        entries[key] = Entry(cells: Array(cells), state: state, lineInfo: built.0, prepared: built.1, lastUse: draw)
        return built
    }

    /// A fast 64-bit hash of the cells (multiply-xorshift over 8-byte words).
    static func hash (_ bytes: UnsafeRawBufferPointer, state: State) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325 ^ UInt64(bitPattern: Int64(state.cols))
        h ^= (state.customBlockGlyphs ? 1 : 0) << 8 | UInt64(state.linkMode) << 16 | (state.commandActive ? 1 : 0) << 24
        let words = bytes.count / 8
        if words > 0 {
            let base = bytes.baseAddress!
            for i in 0..<words {
                let w = base.loadUnaligned(fromByteOffset: i * 8, as: UInt64.self)
                h = (h ^ w) &* 0x9E3779B97F4A7C15
                h ^= h >> 29
            }
        }
        var tail: UInt64 = 0
        for i in (words * 8)..<bytes.count {
            tail = tail << 8 | UInt64(bytes[i])
        }
        h = (h ^ tail ^ UInt64(bytes.count)) &* 0xBF58476D1CE4E5B9
        return h ^ (h >> 31)
    }
}
#endif
