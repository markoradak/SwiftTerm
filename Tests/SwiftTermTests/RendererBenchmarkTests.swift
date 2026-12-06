//
//  RendererBenchmarkTests.swift
//
//  Main-thread cost of a frame under each renderer: CoreText (a CTLine per
//  dirty row, typeset and drawn on the CPU) and Metal (a glyph atlas and a quad
//  per cell). Off unless SWIFTTERM_RENDER_BENCH=1; run it in release:
//
//    SWIFTTERM_RENDER_BENCH=1 swift test -c release -Xswiftc -enable-testing \
//      --filter RendererBenchmarkTests
//

#if os(macOS) && canImport(MetalKit)
import XCTest
import AppKit
import Metal
import MetalKit
@testable import SwiftTerm

final class RendererBenchmarkTests: XCTestCase {

    private final class CountingView: TerminalView {
        var draws = 0
        override func draw(_ dirtyRect: NSRect) {
            draws += 1
            super.draw(dirtyRect)
        }
    }

    private struct Workload {
        let name: String
        /// The bytes of frame `n`.
        let frame: (Int, _ cols: Int, _ rows: Int) -> [UInt8]
    }

    private static let words = ["compile", "render", "test", "agent", "write", "func",
                                "struct", "return", "let", "var", "import", "self"]

    /// A line of coloured tokens, the way an agent's syntax-highlighted output looks.
    private static func styledLine(_ seed: Int, cols: Int) -> String {
        var line = ""
        var visible = 0
        var i = seed
        while visible < cols - 12 {
            let word = words[i % words.count]
            line += "\u{1b}[38;5;\(40 + (i * 7) % 180)m\(word) "
            visible += word.count + 1
            i += 1
        }
        return line + "\u{1b}[0m"
    }

    private static let workloads: [Workload] = [
        // An agent's live area: its last 15 rows redrawn, 3 of them changed.
        Workload(name: "agent stream (15 rows redrawn)") { n, cols, rows in
            var s = "\u{1b}[?2026h"
            for r in (rows - 15)..<rows {
                let changes = r >= rows - 3
                s += "\u{1b}[\(r + 1);1H" + styledLine(changes ? n + r : r, cols: cols) + "\u{1b}[K"
            }
            return Array((s + "\u{1b}[?2026l").utf8)
        },
        // Build or log output: five lines a frame, the whole screen scrolls.
        Workload(name: "scrolling log (5 lines/frame)") { n, cols, _ in
            var s = ""
            for k in 0..<5 { s += "\r\n[\(n * 5 + k)] " + styledLine(n * 5 + k, cols: cols - 10) }
            return Array(s.utf8)
        },
        // A full-screen TUI moving its content one row a frame (a scrolling diff).
        Workload(name: "full repaint, shifted") { n, cols, rows in
            var s = "\u{1b}[?2026h\u{1b}[H"
            for r in 0..<rows { s += styledLine(n + r, cols: cols) + "\u{1b}[K" + (r < rows - 1 ? "\r\n" : "") }
            return Array((s + "\u{1b}[?2026l").utf8)
        },
        // Every row new every frame (htop): nothing to reuse.
        Workload(name: "full repaint, all new") { n, cols, rows in
            var s = "\u{1b}[?2026h\u{1b}[H"
            for r in 0..<rows {
                s += "\(n)|\(r) " + styledLine(n * 7919 + r * 31, cols: cols - 8) + "\u{1b}[K" + (r < rows - 1 ? "\r\n" : "")
            }
            return Array((s + "\u{1b}[?2026l").utf8)
        },
    ]

    private func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : .nan
    }

    private func threadCPU() -> Double {
        var ts = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &ts)
        return Double(ts.tv_sec) * 1000 + Double(ts.tv_nsec) / 1_000_000
    }

    private func makeView(metal: Bool) throws -> (CountingView, NSWindow) {
        let frame = CGRect(x: 0, y: 0, width: 1100, height: 760)
        let view = CountingView(frame: frame)
        view.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        view.wantsLayer = true
        view.layerContentsRedrawPolicy = .onSetNeedsDisplay
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(view)
        if metal { try view.setUseMetal(true) }
        return (view, window)
    }

    /// Median and 90th percentile of the frames' main-thread milliseconds.
    private func stats(_ samples: [Double]) -> (median: Double, p90: Double, total: Double) {
        let sorted = samples.sorted()
        return (sorted[sorted.count / 2], sorted[Int(Double(sorted.count) * 0.9)], samples.reduce(0, +))
    }

    private func run(_ workload: Workload, metal: Bool, frames: Int, rowCache: Bool = true) throws -> [Double] {
        let (view, window) = try makeView(metal: metal)
        view.rowRenderCache.isEnabled = rowCache
        defer { window.close() }
        let terminal = view.getTerminal()
        let cols = terminal.cols, rows = terminal.rows
        // Warm up: fill the screen, build the glyph atlas / font caches.
        for n in 0..<40 {
            terminal.feed(byteArray: workload.frame(n, cols, rows))
            render(view, metal: metal)
            Thread.sleep(forTimeInterval: 0.004)
        }
        var samples: [Double] = []
        let drawsBefore = view.draws
        for n in 40..<(40 + frames) {
            terminal.feed(byteArray: workload.frame(n, cols, rows))
            let start = threadCPU()
            render(view, metal: metal)
            samples.append(threadCPU() - start)
            // Let the GPU finish the frame (one in flight), outside the timing.
            Thread.sleep(forTimeInterval: 0.004)
            if metal { XCTAssertNil(view.metalDirtyRange, "frame \(n) wasn't drawn") }
        }
        if !metal { XCTAssertGreaterThan(view.draws, drawsBefore, "CoreText never drew") }
        print(String(format: "  %@ %dx%d", metal ? "metal" : "coretext", cols, rows))
        return samples
    }

    private func render(_ view: CountingView, metal: Bool) {
        view.updateDisplay(notifyAccessibility: false)
        if metal {
            view.metalView?.draw()
        } else {
            view.displayIfNeeded()
        }
    }

    /// One renderer, one workload, for a profiler:
    /// SWIFTTERM_RENDER_PROFILE=metal|coretext, SWIFTTERM_RENDER_WORKLOAD=0|1|2.
    func testProfileOneRenderer() throws {
        let env = ProcessInfo.processInfo.environment
        guard let which = env["SWIFTTERM_RENDER_PROFILE"] else { throw XCTSkip("Set SWIFTTERM_RENDER_PROFILE") }
        let workload = Self.workloads[Int(env["SWIFTTERM_RENDER_WORKLOAD"] ?? "0") ?? 0]
        let samples = try run(workload, metal: which == "metal", frames: 3000)
        print(String(format: "%@ %@: median %.2f ms", which, workload.name, stats(samples).median))
    }

    func testRendererCost() throws {
        guard ProcessInfo.processInfo.environment["SWIFTTERM_RENDER_BENCH"] == "1" else {
            throw XCTSkip("Set SWIFTTERM_RENDER_BENCH=1 to run")
        }
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let frames = 300
        var report = "\nSwitching Metal on (wall ms, includes the first frame):"
        for _ in 0..<4 {
            let (view, window) = try makeView(metal: false)
            view.getTerminal().feed(text: Self.styledLine(1, cols: 120))
            let start = CFAbsoluteTimeGetCurrent()
            try view.setUseMetal(true)
            view.updateDisplay(notifyAccessibility: false)
            view.metalView?.draw()
            report += String(format: " %.1f", (CFAbsoluteTimeGetCurrent() - start) * 1000)
            window.close()
        }
        // What each view adds to the footprint, by renderer, after a full
        // screen of coloured text has been drawn twice.
        for metal in [false, true] {
            var views: [(CountingView, NSWindow)] = []
            let before = footprintMB()
            for _ in 0..<6 {
                let (view, window) = try makeView(metal: metal)
                let t = view.getTerminal()
                for n in 0..<2 {
                    t.feed(byteArray: Self.workloads[3].frame(n, t.cols, t.rows))
                    render(view, metal: metal)
                    Thread.sleep(forTimeInterval: 0.02)
                }
                views.append((view, window))
            }
            let scale = views[0].1.backingScaleFactor
            report += String(format: "\n%@: %.1f MB per view (1100×760 pt at %.0f×)",
                             metal ? "Metal" : "CoreText", (footprintMB() - before) / 6, scale)
            views.forEach { $0.1.close() }
        }
        report += "\n\nMain-thread ms per frame (median / p90), \(frames) frames:\n"
        for workload in Self.workloads {
            let uncached = stats(try run(workload, metal: false, frames: frames, rowCache: false))
            let core = stats(try run(workload, metal: false, frames: frames))
            let gpu = stats(try run(workload, metal: true, frames: frames))
            report += String(format: "  %-30@ CoreText %5.2f / %5.2f   cached %5.2f / %5.2f   Metal %5.2f / %5.2f\n",
                             workload.name as NSString, uncached.median, uncached.p90,
                             core.median, core.p90, gpu.median, gpu.p90)
        }
        print(report)
    }
}
#endif
