//
//  BufferLine.swift
//  SwiftTerm
//
//  Created by Miguel de Icaza on 3/26/19.
//  Copyright © 2019 Miguel de Icaza. All rights reserved.
//

import Foundation

/// BufferLines represents a single line of text displayed on the terminal

public final class BufferLine: CustomDebugStringConvertible {
    public enum RenderLineMode {
        /// Render each character using a single cell
        case single
        /// Render character using two cells
        case doubleWidth
        /// Render the top of a character using two cells
        case doubledTop
        /// Renders the bottom of a character, using two cells
        case doubledDown
    }
    /// Whether this line continues the one above it (the text wrapped at the margin).
    public internal(set) var isWrapped: Bool
    var renderMode: RenderLineMode = .single
    /// Incremented whenever this line's rendered content actually changes.
    /// A renderer can cache per-line work against it. It deliberately does NOT
    /// move when a cell is rewritten with identical content, because agent TUIs
    /// repaint whole screens and a write-counting version would never be stable.
    public private(set) var version: UInt64 = 0

    @inline(__always)
    func bumpVersion () { version &+= 1 }

    private var data: UnsafeMutableBufferPointer<CharData>
    private var dataSize: Int
    /// Cells held in `data`; the rest of the line, up to `dataSize`, is `tail`.
    /// Equal to `dataSize` except in a line `compact()` shortened.
    ///
    /// A line is as wide as the terminal, and most lines in scrollback hold
    /// far less: in a 200-column pane a 40-character line was 3.2 KB, 80% of it
    /// copies of one blank cell. Scrolling a line off the screen stores it only
    /// up to its last different cell (`Terminal.scroll`). Reads see the same
    /// cells either way; a write first restores the full line
    /// (`materializeIfNeeded`), so no other code knows.
    private var stored: Int
    private var tail: CharData

    private var fillCharacter: CharData //used to initialise data

    var images: [TerminalImage]?

    public init (cols: Int, fillData: CharData? = nil, isWrapped: Bool = false)
    {
        self.fillCharacter = (fillData == nil) ? CharData.Null : fillData!
        let buf = UnsafeMutableBufferPointer<CharData>.allocate(capacity: cols)
        buf.initialize(repeating: fillCharacter)
        data = buf
        dataSize = cols
        stored = cols
        tail = fillCharacter
        self.isWrapped = isWrapped
    }

    public init (from other: BufferLine)
    {
        fillCharacter = other.fillCharacter
        isWrapped = other.isWrapped
        renderMode = other.renderMode
        images = other.images
        let otherStored = other.stored
        let buf = UnsafeMutableBufferPointer<CharData>.allocate(capacity: otherStored)
        #if os(Linux) || os(Windows)
        for i in 0..<otherStored {
            buf.initializeElement(at: i, to: other.data[i])
        }
        #else
        _ = buf.initialize(fromContentsOf: other.data[0..<otherStored])
        #endif
        
        data = buf
        dataSize = other.dataSize
        stored = otherStored
        tail = other.tail
    }

    // MARK: Compact storage

    /// The cell at `index` (< `dataSize`), whether stored or part of `tail`.
    @inline(__always)
    private func cell (_ index: Int) -> CharData {
        index < stored ? data [index] : tail
    }

    /// Whether `compact()` shortened this line (for tests).
    var isCompact: Bool { stored < dataSize }

    /// Bytes `data` holds (for tests).
    var storedBytes: Int { data.count * MemoryLayout<CharData>.stride }

    /// Stores the line only up to its last cell that differs from the cells
    /// after it, when that saves at least `minimumSaving` cells.
    func compact (minimumSaving: Int = 8) {
        guard stored == dataSize, dataSize > 0 else { return }
        let last = data [dataSize - 1]
        var end = dataSize - 1
        while end > 0 && data [end - 1].rendersSame (as: last) {
            end -= 1
        }
        guard dataSize - end >= minimumSaving else { return }
        let buf = UnsafeMutableBufferPointer<CharData>.allocate(capacity: end)
        if end > 0 {
            #if os(Linux) || os(Windows)
            for i in 0..<end { buf.initializeElement(at: i, to: data[i]) }
            #else
            _ = buf.initialize(fromContentsOf: data[0..<end])
            #endif
        }
        data.deinitialize()
        data.deallocate()
        data = buf
        stored = end
        tail = last
    }

    /// Restores the full line before a write.
    @inline(__always)
    private func materializeIfNeeded () {
        if stored < dataSize { materialize() }
    }

    private func materialize () {
        let buf = UnsafeMutableBufferPointer<CharData>.allocate(capacity: dataSize)
        for i in 0..<stored { buf.initializeElement(at: i, to: data[i]) }
        for i in stored..<dataSize { buf.initializeElement(at: i, to: tail) }
        data.deinitialize()
        data.deallocate()
        data = buf
        stored = dataSize
    }

    deinit {
        data.deinitialize()
        data.deallocate()
    }

    /// Returns the number of CharData cells in this row
    public var count: Int {
        get {
            return dataSize
        }
    }

    /// The first `count` cells as raw bytes, for comparing a row with an
    /// earlier copy of it.
    func withCellBytes<R> (count: Int, _ body: (UnsafeRawBufferPointer) -> R) -> R {
        let n = max(0, min(count, dataSize))
        if n <= stored {
            return body(UnsafeRawBufferPointer(start: data.baseAddress, count: n * MemoryLayout<CharData>.stride))
        }
        // A compact line, shown while scrolled back: lay its cells out without
        // keeping the full line.
        let cells = (0..<n).map { cell($0) }
        return cells.withUnsafeBytes(body)
    }

    public func getData() -> [CharData] {
        (0..<dataSize).map { cell($0) }
    }

    /// Accesses the CharIndex at the specified position
    public subscript (index : Int /*, callingMethod: String = #function */) -> CharData {
        get {
            // The x value in a buffer can point beyond the column, due to the way that we allow
            // buffer.x to grow (this is to support some wrapmodes and write on the edge)
            if index < stored {
                return data [index]
            }
            let dataSize = self.dataSize
            if index >= dataSize {
                /* print ("Warning: the method \(callingMethod) has not been audited to clamp buffer.x to cols-1; fixing") */
                return cell (dataSize-1)
            }
            return tail
        }
        set(value) {
            materializeIfNeeded()
            if index >= dataSize {
                // All bugs I was aware of have been handled, but keep this message here to
                // help future refactorings.
                print("BufferLine: You passed an index out of range, adjusting to prevent crash, but you should debug")
                if !data[dataSize-1].rendersSame(as: value) { bumpVersion() }
                data[dataSize-1] = value
            } else {
                if !data[index].rendersSame(as: value) { bumpVersion() }
                data[index] = value
            }
        }
    }

    /// Returns the number of character cells the element at this position occupies.
    public func getWidth (index: Int) -> Int {
        return Int (cell (index).width)
    }

    func clear(with attribute: Attribute) {
        bumpVersion()
        let empty = CharData(attribute: attribute)
        fillWhole(with: empty)
        images = nil
    }

    /// Sets every cell, giving a compact line full storage without copying
    /// cells about to be overwritten (recycling reuses scrollback lines).
    private func fillWhole (with value: CharData) {
        if stored < dataSize {
            data.deinitialize()
            data.deallocate()
            data = UnsafeMutableBufferPointer<CharData>.allocate(capacity: dataSize)
            data.initialize(repeating: value)
            stored = dataSize
        } else {
            data.update(repeating: value)
        }
    }
    /// Test whether contains any chars.
    public func hasContent (index: Int) -> Bool {
        let c = cell (index)
        return c.code != 0 || c.attribute != CharData.defaultAttr;
    }

    /// True if the buffer line has any values stored in it, false otherwise
    public func hasAnyContent () -> Bool {
        for i in 0..<stored {
            if hasContent(index: i) {
                return true
            }
        }
        return stored < dataSize && hasContent(index: stored)
    }

    /// Repeatedly inserts a CharData elements into the buffer line.
    /// - Parameters:
    ///  - pos: position where to insert the data
    ///  - n: the number of times the data is inserted
    ///  - fillData: the data that will be filled into the line
    public func insertCells (pos: Int, n: Int, rightMargin: Int, fillData: CharData)
    {
        bumpVersion()
        materializeIfNeeded()
        let len = rightMargin + 1
        let pos = pos % len
        if n < len - pos {
            for i in (0..<len-pos-n).reversed() {
                data [pos+n+i] = data [pos+i]
            }
            for i in 0..<n {
                data [pos+i] = fillData
            }
        } else {
            for i in pos..<len {
                data [i] = fillData
            }
        }
    }

    /// Removes the cells at the specified position, shifting data leftwards
    public func deleteCells (pos: Int, n: Int, rightMargin: Int, fillData: CharData)
    {
        bumpVersion()
        materializeIfNeeded()
        let len = rightMargin + 1
        let p = pos % len
        if n < len - p {
            for i in 0..<len-pos-n {
                data [pos+i] = data [pos+n+i]
            }
            for i in len-n..<len {
                data [i] = fillData
            }
        } else {
            for i in pos..<len {
                data [i] = fillData
            }
        }
    }

    /// Replaces the cells in the start to end range with the specified fill data
    public func replaceCells (start: Int, end: Int, fillData : CharData)
    {
        bumpVersion()
        materializeIfNeeded()
        let length = dataSize
        var idx = start
        while idx < end && idx < length {
            data [idx] = fillData
            idx += 1
        }
    }

    /// Resizes the buffer line, if the new size is larger, the empty region is filled with
    /// `fillData` values, if it is smaller, the data is trimmed
    public func resize (cols: Int, fillData: CharData)
    {
        bumpVersion()
        materializeIfNeeded()
        defer { stored = dataSize }
        let len = dataSize
        if len == cols {
            return
        }

        if cols > len {
            let newBuf = UnsafeMutableBufferPointer<CharData>.allocate(capacity: cols)
            
            // Copy existing data
#if os(Linux) || os(Windows)
            if len > 0 {
                for i in 0..<len {
                    newBuf.initializeElement(at: i, to: data[i])
                }
            }
#else
            if len > 0 {
                _ = newBuf.initialize(fromContentsOf: data[0..<len])
            }
#endif
            
            // Fill remainder with fillData
            for i in len..<cols {
                newBuf.initializeElement(at: i, to: fillData)
            }
            data.deallocate()
            data = newBuf
            dataSize = cols
        } else {
            if cols > 0 {
                let newBuf = UnsafeMutableBufferPointer<CharData>.allocate(capacity: cols)
#if os(Linux) || os(Windows)
                for i in 0..<cols {
                    newBuf.initializeElement(at: i, to: data[i])
                }
#else
                _ = newBuf.initialize(fromContentsOf: data[0..<cols])
#endif
                data.deinitialize()
                data.deallocate()
                data = newBuf
                dataSize = cols
            } else {
                data.deinitialize()
                data.deallocate()
                data = UnsafeMutableBufferPointer<CharData>.allocate(capacity: 0)
                dataSize = 0
            }
        }
    }

    /// Fills the entire bufferline with the specified ``CharData``
    public func fill (with: CharData)
    {
        bumpVersion()
        fillWhole(with: with)
    }

    /// Fills the specified region of the bufferline with the specified ``CharData``
    /// - Parameters:
    ///  - with: the ``CharData`` to fill the region with
    ///  - atCol: starting column to fill at
    ///  - len: number of columns to fill
    public func fill (with: CharData, atCol: Int, len: Int)
    {
        bumpVersion()
        materializeIfNeeded()
        for i in 0..<len {
            data [i+atCol] = with
        }
    }

    /// Fills the current BufferLine with the contents of another BufferLine.
    public func copyFrom (line: BufferLine)
    {
        bumpVersion()
        // Copying a line onto itself changes nothing, and reading a compact
        // line after freeing its storage would.
        if line === self { return }
        let srcSize = line.dataSize
        if data.count < srcSize {
            data.deinitialize()
            data.deallocate()
            data = UnsafeMutableBufferPointer<CharData>.allocate(capacity: srcSize)
            for i in 0..<srcSize {
                data.initializeElement(at: i, to: line.cell(i))
            }
        } else {
            for i in 0..<srcSize {
                data[i] = line.cell(i)
            }
        }
        dataSize = srcSize
        stored = srcSize
        isWrapped = line.isWrapped
    }

    /// Returns the trimmed length in terms of cells used from the BufferLine
    ///
    public func getTrimmedLength () -> Int
    {
        if stored < dataSize && tail.code != 0 {
            return dataSize - 1 + Int(tail.width)
        }
        for i in (0..<stored).reversed() {
            if data [i].code != 0 {
                return i + Int(data[i].width)
            }
        }
        return 0
    }

    /// Copies a range of CharData elements from another bufferline into this one
    /// - Parameters:
    ///  - src: the buffer line to copy from
    ///  - srcCol: the column index in the other buffer line
    ///  - dstCol: the destination in this buffer line
    ///  - len: the number of elements to copy
    public func copyFrom (_ src: BufferLine, srcCol: Int, dstCol: Int, len: Int)
    {
        bumpVersion()
        materializeIfNeeded()
        if src === self && srcCol > dstCol {
            // Overlapping forward copy: go left-to-right (already safe)
            for i in 0..<len {
                data[dstCol + i] = data[srcCol + i]
            }
        } else if src === self && srcCol < dstCol {
            // Overlapping backward copy: go right-to-left to avoid clobbering
            for i in stride(from: len - 1, through: 0, by: -1) {
                data[dstCol + i] = data[srcCol + i]
            }
        } else {
            for i in 0..<len {
                data[dstCol + i] = src.cell(srcCol + i)
            }
        }
    }

    /// Returns the contents of the line as a string in the specified range
    /// - Parameter trimRight: if `true`, then this will trim any empty space from the right side
    /// of the terminal, otherwise, blanks will be included
    /// - Parameter startCol: the starting column to copy the data from, defaults toe zero if not provided
    /// - Parameter endCol: the end column (not included) to consume.  If the value -1, this copies all the way to the end
    /// - Returns: a string containing the contents of the BufferLine from [startCol..<endCol]
    public func translateToString (trimRight: Bool = false, startCol: Int = 0, endCol: Int = -1, skipNullCellsFollowingWide: Bool = false, characterProvider: ((CharData) -> Character)? = nil) -> String
    {
        var ec = endCol == -1 ? dataSize : endCol
        if trimRight {
            ec = max (startCol, min (ec, getTrimmedLength()))
        }
        let limit = max(ec, startCol)
        if !skipNullCellsFollowingWide {
            var result = ""
            for i in startCol..<limit {
                let c = cell (i)
                let character = characterProvider?(c) ?? c.getCharacter ()
                result.append (character)
            }
            return result
        }
        var result = ""
        var idx = startCol
        while idx < limit {
            if idx > 0 && cell (idx).code == 0 && cell (idx-1).width == 2 {
                idx += 1
                continue
            }
            let current = cell (idx)
            let character = characterProvider?(current) ?? current.getCharacter ()
            result.append (character)
            if current.width == 2 {
                let nextIndex = idx + 1
                if nextIndex < limit && cell (nextIndex).code == 0 {
                    idx += 2
                    continue
                }
            }
            idx += 1
        }
        return result
    }

    /// Attaches the specified terminal image to this buffer line.
    /// This method is internal - use Buffer.attachImage() to attach images with proper tracking.
    func attach (image: TerminalImage) {
        bumpVersion()
        if var imageArray = self.images {
            imageArray.append (image)
            images = imageArray
        } else {
            images = [image]
        }
    }

    public var debugDescription: String {
        get {
            translateToString()
        }
    }
}
