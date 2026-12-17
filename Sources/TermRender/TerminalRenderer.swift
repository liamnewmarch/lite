import CoreText
import Foundation
import Metal
import QuartzCore
import Synchronization
import TermCore

/// Turns a `GridSnapshot` into pixels.
///
/// Each frame:
/// 1. Walk the grid on the CPU and build three instance lists: background rects,
///    glyph quads, decoration rects (underline/strikethrough/cursor shapes), and curly
///    underline bands.
/// 2. Copy them into one GPU buffer (one of three, rotated; see `inflight`).
/// 3. Encode a render pass: clear to the background colour, then one instanced draw
///    per list (plus two for the debug overlay). Each draw is "draw this 4-vertex
///    quad N times", where the shader reads instance i's data from the buffer.
///
/// We rebuild every instance every frame: a 200×60 grid is ~12k cells, which takes
/// well under a millisecond. Dirty-row tracking will make this incremental later if
/// the overlay says it matters.
@MainActor
public final class TerminalRenderer {
    public let context: RenderContext
    public private(set) var atlas: GlyphAtlas
    public var palette: Palette
    public var showsOverlay = false
    /// `background-opacity`: alpha of the default background (the clear colour), 0…1.
    public var backgroundOpacity: Double = 1
    /// `background-opacity-cells`: coloured cell backgrounds get `backgroundOpacity` too.
    /// The selection, find highlights and the cursor stay solid.
    public var backgroundOpacityCells = true

    public var metrics: FontMetrics { atlas.fonts.metrics }

    /// CPU time to build + encode the last frame, and GPU time of the last completed frame.
    public var lastFrameTimes: (cpuMs: Double, gpuMs: Double) {
        let t = timings.snapshot()
        return (t.cpuMs, t.gpuMs)
    }

    // Triple buffering: the CPU fills buffer N+1 while the GPU may still be reading
    // buffers N and N−1. The semaphore stops the CPU getting more than 3 frames ahead
    // (which would mean overwriting data the GPU hasn't read yet).
    private static let maxInflight = 3
    private var buffers: [(any MTLBuffer)?] = Array(repeating: nil, count: maxInflight)
    private var bufferIndex = 0
    private let inflight = DispatchSemaphore(value: maxInflight)

    private let timings = Timings()
    private var rects: [RectInstance] = []
    private var glyphs: [GlyphInstance] = []
    private var decorations: [RectInstance] = []
    /// Curly underlines: one band per cell, the wave drawn by `curly_fragment`.
    private var curls: [RectInstance] = []
    private var overlayRects: [RectInstance] = []
    private var overlayGlyphs: [GlyphInstance] = []

    public init(context: RenderContext, font: CTFont, scale: CGFloat, palette: Palette) {
        self.context = context
        self.palette = palette
        atlas = GlyphAtlas(fonts: FontSet(font: font, scale: scale), device: context.device, queue: context.queue)
    }

    /// Rebuilds fonts and the atlas, e.g. when the window moves to a display with a
    /// different scale factor, or the font changes.
    public func setFont(_ font: CTFont, scale: CGFloat) {
        atlas = GlyphAtlas(fonts: FontSet(font: font, scale: scale), device: context.device, queue: context.queue)
    }

    public var scale: CGFloat { metrics.scale }

    /// Renders `grid` with its top-left cell at `origin` (px) into the layer's next drawable.
    public func draw(_ grid: GridSnapshot, in layer: CAMetalLayer, origin: (x: Int, y: Int),
                     presentsWithTransaction: Bool = false) {
        inflight.wait()
        guard let drawable = layer.nextDrawable() else {
            inflight.signal()
            return
        }
        let cb = encode(grid, into: drawable.texture, origin: origin)
        layer.presentsWithTransaction = presentsWithTransaction
        if presentsWithTransaction {
            // During live resize: present in sync with the window's Core Animation
            // transaction so the content never lags (or stretches) behind the frame.
            cb.commit()
            cb.waitUntilScheduled()
            drawable.present()
        } else {
            cb.present(drawable)
            cb.commit()
        }
    }

    /// Renders offscreen and returns the image: the `--snapshot` debug mode, and a
    /// stand-in for Metal frame capture (unavailable without Xcode).
    public func renderImage(_ grid: GridSnapshot, width: Int, height: Int, origin: (x: Int, y: Int)) -> CGImage? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: RenderContext.pixelFormat,
                                                            width: width, height: height, mipmapped: false)
        desc.usage = .renderTarget
        desc.storageMode = .shared
        guard let texture = context.device.makeTexture(descriptor: desc) else { return nil }
        inflight.wait()
        let cb = encode(grid, into: texture, origin: origin)
        cb.commit()
        cb.waitUntilCompleted()

        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        texture.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        // BGRA8 in memory = 32-bit little-endian with alpha first.
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue
                                                | CGImageAlphaInfo.premultipliedFirst.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// Builds instances and encodes the frame into `target`. The caller commits.
    /// Must be balanced by a prior `inflight.wait()`; the completion handler signals.
    private func encode(_ grid: GridSnapshot, into target: any MTLTexture, origin: (x: Int, y: Int)) -> any MTLCommandBuffer {
        let cpuStart = ContinuousClock.now

        buildInstances(grid, origin: origin)
        let viewport = (w: target.width, h: target.height)
        if showsOverlay { buildOverlay(grid: grid, viewport: viewport) } else {
            overlayRects.removeAll(keepingCapacity: true)
            overlayGlyphs.removeAll(keepingCapacity: true)
        }

        // Pack all lists into one buffer, back to back.
        let sizes = [
            rects.count * MemoryLayout<RectInstance>.stride,
            glyphs.count * MemoryLayout<GlyphInstance>.stride,
            decorations.count * MemoryLayout<RectInstance>.stride,
            curls.count * MemoryLayout<RectInstance>.stride,
            overlayRects.count * MemoryLayout<RectInstance>.stride,
            overlayGlyphs.count * MemoryLayout<GlyphInstance>.stride,
        ]
        let buffer = instanceBuffer(minLength: max(sizes.reduce(0, +), 64))
        var offsets: [Int] = []
        var cursor = 0
        func copy<T>(_ array: [T]) {
            offsets.append(cursor)
            array.withUnsafeBytes { src in
                if src.count > 0 { (buffer.contents() + cursor).copyMemory(from: src.baseAddress!, byteCount: src.count) }
                cursor += src.count
            }
        }
        copy(rects); copy(glyphs); copy(decorations); copy(curls); copy(overlayRects); copy(overlayGlyphs)

        // A render pass: which texture to draw into, and to clear it first.
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        // Premultiplied (colour × alpha): the layer composites its pixels that way, like
        // everything the shaders write. Text drawn over a see-through pixel raises its
        // alpha, so text stays solid.
        let bg = palette.background
        let a = backgroundOpacity
        pass.colorAttachments[0].clearColor = MTLClearColor(red: Double(bg.r) / 255 * a, green: Double(bg.g) / 255 * a,
                                                            blue: Double(bg.b) / 255 * a, alpha: a)

        let cb = context.queue.makeCommandBuffer()!
        let enc = cb.makeRenderCommandEncoder(descriptor: pass)!
        var uniforms = Uniforms(viewportSize: SIMD2(Float(viewport.w), Float(viewport.h)))
        enc.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
        enc.setFragmentTexture(atlas.gray.texture, index: 0)
        enc.setFragmentTexture(atlas.color.texture, index: 1)

        func drawQuads(_ pipeline: any MTLRenderPipelineState, _ count: Int, _ offset: Int) {
            guard count > 0 else { return }
            enc.setRenderPipelineState(pipeline)
            enc.setVertexBuffer(buffer, offset: offset, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: count)
        }
        drawQuads(context.rectReplacePipeline, rects.count, offsets[0])
        drawQuads(context.glyphPipeline, glyphs.count, offsets[1])
        drawQuads(context.rectPipeline, decorations.count, offsets[2])
        drawQuads(context.curlyPipeline, curls.count, offsets[3])
        drawQuads(context.rectPipeline, overlayRects.count, offsets[4])
        drawQuads(context.glyphPipeline, overlayGlyphs.count, offsets[5])
        enc.endEncoding()

        let timings = self.timings
        let semaphore = inflight
        cb.addCompletedHandler { cb in
            timings.recordGPU(ms: (cb.gpuEndTime - cb.gpuStartTime) * 1000)
            semaphore.signal()
        }
        timings.recordCPU(ms: (ContinuousClock.now - cpuStart).milliseconds,
                          instances: rects.count + glyphs.count + decorations.count + curls.count)
        return cb
    }

    private func instanceBuffer(minLength: Int) -> any MTLBuffer {
        bufferIndex = (bufferIndex + 1) % Self.maxInflight
        if let b = buffers[bufferIndex], b.length >= minLength { return b }
        // Grow with headroom so resizing the window doesn't reallocate every frame.
        let b = context.device.makeBuffer(length: minLength * 3 / 2, options: .storageModeShared)!
        buffers[bufferIndex] = b
        return b
    }

    // MARK: - Building instances

    private func buildInstances(_ grid: GridSnapshot, origin: (x: Int, y: Int)) {
        rects.removeAll(keepingCapacity: true)
        glyphs.removeAll(keepingCapacity: true)
        decorations.removeAll(keepingCapacity: true)
        curls.removeAll(keepingCapacity: true)

        let m = metrics
        let cw = m.cellWidth, ch = m.cellHeight
        let defaultBG = palette.background
        let cursor = grid.cursor
        let selection = grid.selection
        let finds = grid.findHighlights // by row, then column
        let findMatchBG = palette.findMatchBackground
        var findIndex = 0
        // Alpha of plain coloured cell backgrounds (`background-opacity-cells`).
        let cellAlpha: UInt8 = backgroundOpacityCells ? UInt8((backgroundOpacity * 255).rounded()) : 255

        for row in 0..<grid.rows {
            let y = origin.y + row * ch
            // This row's find highlights: finds[rowFinds].
            while findIndex < finds.count && finds[findIndex].row < row { findIndex += 1 }
            var findEnd = findIndex
            while findEnd < finds.count && finds[findEnd].row == row { findEnd += 1 }
            let rowFinds = findIndex..<findEnd
            // Merge runs of same-coloured backgrounds into one rect.
            var runStart = 0
            var runColor: UInt32? // packed, with alpha

            for col in 0..<grid.cols {
                let cell = grid[col, row]
                var fg = palette.resolve(cell.fg, foreground: true)
                var bg = palette.resolve(cell.bg, foreground: false)
                if cell.attrs.contains(.inverse) { swap(&fg, &bg) }
                var bgAlpha = cellAlpha // highlights below stay solid
                // Find: the current match, then other matches; the selection and cursor win.
                if !rowFinds.isEmpty, let h = finds[rowFinds].first(where: { $0.cols.contains(col) }) {
                    if h.isCurrent {
                        bg = Palette.findCurrentBackground
                        fg = Palette.findCurrentForeground
                    } else {
                        bg = findMatchBG
                    }
                    bgAlpha = 255
                }
                if let selection, selection.contains(col: col, row: row) {
                    bg = palette.selectionBackground
                    if let sfg = palette.selectionForeground { fg = sfg }
                    bgAlpha = 255
                }
                let isCursor = cursor.visible && cursor.style == .block && cursor.col == col && cursor.row == row
                if isCursor { bg = palette.cursor; fg = palette.cursorText; bgAlpha = 255 }
                if cell.attrs.contains(.dim) { fg = fg.mixed(with: bg, 0.5) }

                // Background runs (the clear colour already covers default-bg cells).
                let wanted: UInt32? = bg == defaultBG && bgAlpha == cellAlpha ? nil : bg.packed(alpha: bgAlpha)
                if wanted != runColor {
                    if let c = runColor { appendRect(&rects, origin.x + runStart * cw, y, (col - runStart) * cw, ch, c) }
                    runStart = col
                    runColor = wanted
                }

                if cell.attrs.contains(.wideTrailer) { continue }
                let span = cell.attrs.contains(.wide) ? 2 : 1
                let x = origin.x + col * cw

                if !cell.attrs.contains(.invisible), cell.scalar != 0, cell.scalar != 0x20 {
                    let variant: FontSet.Variant = switch (cell.attrs.contains(.bold), cell.attrs.contains(.italic)) {
                    case (true, true): .boldItalic
                    case (true, false): .bold
                    case (false, true): .italic
                    case (false, false): .regular
                    }
                    // Clusters (e.g. n + combining tilde) must not take the ASCII fast path,
                    // which is keyed by the first scalar alone.
                    let key = cell.cluster == 0 ? cell.scalar : GlyphAtlas.noFastPath
                    let e = atlas.entry(scalar: key, text: grid.text(col: col, row: row) ?? " ", variant: variant, span: span)
                    if !e.isEmpty {
                        glyphs.append(GlyphInstance(
                            x: Int16(clamping: x + Int(e.offsetX)), y: Int16(clamping: y + m.baseline + Int(e.offsetY)),
                            w: e.width, h: e.height, atlasX: e.atlasX, atlasY: e.atlasY,
                            color: fg.packed(), flags: e.isColor ? 1 : 0))
                    }
                }
                if cell.attrs.contains(.underline) {
                    let color = cell.underlineColor == .default ? fg : palette.resolve(cell.underlineColor, foreground: true)
                    appendUnderline(cell.underlineStyle, x: x, y: y, width: span * cw, origin: origin.x, color: color.packed())
                }
                if cell.attrs.contains(.strikethrough) {
                    appendRect(&decorations, x, y + m.strikethroughY, span * cw, m.underlineThickness, fg.packed())
                }
            }
            if let c = runColor { appendRect(&rects, origin.x + runStart * cw, y, (grid.cols - runStart) * cw, ch, c) }
        }

        // Non-block cursor shapes draw over the text.
        if cursor.visible, cursor.style != .block, cursor.row < grid.rows, cursor.col < grid.cols {
            let x = origin.x + cursor.col * cw, y = origin.y + cursor.row * ch
            let thick = max(2, Int((m.scale).rounded()))
            let color = palette.cursor.packed()
            switch cursor.style {
            case .bar: appendRect(&decorations, x, y, thick, ch, color)
            case .underline: appendRect(&decorations, x, y + ch - thick, cw, thick, color)
            case .hollowBlock:
                // Unfocused window: outline only, so it's clear where keys won't go.
                let t = max(1, Int(m.scale.rounded()))
                let w = grid.cursor.col < grid.cols && grid[cursor.col, cursor.row].attrs.contains(.wide) ? 2 * cw : cw
                appendRect(&decorations, x, y, w, t, color)
                appendRect(&decorations, x, y + ch - t, w, t, color)
                appendRect(&decorations, x, y, t, ch, color)
                appendRect(&decorations, x + w - t, y, t, ch, color)
            case .block: break
            }
        }
    }

    /// One cell's underline. Patterns (dots, dashes, waves) repeat per cell, so a run of
    /// cells joins up seamlessly.
    private func appendUnderline(_ style: UnderlineStyle, x: Int, y: Int, width: Int, origin: Int, color: UInt32) {
        let m = metrics
        let t = m.underlineThickness, cw = m.cellWidth, ch = m.cellHeight
        switch style {
        case .single:
            appendRect(&decorations, x, y + m.underlineY, width, t, color)
        case .double:
            // Two lines a thickness apart, moved up if the lower one would leave the cell.
            let top = min(m.underlineY, ch - 3 * t)
            appendRect(&decorations, x, y + top, width, t, color)
            appendRect(&decorations, x, y + top + 2 * t, width, t, color)
        case .dotted:
            // Square dots on a 2t grid counted from the left edge of the text, so neighbouring
            // cells continue the same rhythm even when the cell width isn't a multiple of 2t.
            let step = 2 * t
            var dx = (step - (x - origin) % step) % step
            while dx < width {
                appendRect(&decorations, x + dx, y + m.underlineY, min(t, width - dx), t, color)
                dx += step
            }
        case .dashed:
            // One dash per cell, centred: half the cell, so dashes and gaps alternate evenly.
            let dash = max(t, cw / 2), gap = cw - dash
            var dx = 0
            while dx < width {
                appendRect(&decorations, x + dx + gap / 2, y + m.underlineY, dash, t, color)
                dx += cw
            }
        case .curly:
            // A band 4t tall (at least 4 px) centred on the underline and kept inside the
            // cell. The shader draws one sine period per cell across it, anti-aliased.
            let h = max(4, 4 * t)
            let top = min(ch - h, m.underlineY + t / 2 - h / 2)
            var dx = 0
            while dx < width {
                appendRect(&curls, x + dx, y + top, cw, h, color)
                dx += cw
            }
        }
    }

    private func appendRect(_ list: inout [RectInstance], _ x: Int, _ y: Int, _ w: Int, _ h: Int, _ color: UInt32) {
        list.append(RectInstance(x: Int16(clamping: x), y: Int16(clamping: y),
                                 w: Int16(clamping: w), h: Int16(clamping: h), color: color))
    }

    // MARK: - Debug overlay

    /// A small panel in the top-right corner, drawn with the same atlas as the grid.
    private func buildOverlay(grid: GridSnapshot, viewport: (w: Int, h: Int)) {
        overlayRects.removeAll(keepingCapacity: true)
        overlayGlyphs.removeAll(keepingCapacity: true)
        let t = timings.snapshot()
        let lines = [
            String(format: "cpu %.2f ms  gpu %.2f ms", t.cpuMs, t.gpuMs),
            "grid \(grid.cols)×\(grid.rows)  instances \(t.instances)",
            String(format: "atlas gray %d² %.1f%%  color %d² %.1f%%",
                   atlas.gray.size, atlas.gray.usage * 100, atlas.color.size, atlas.color.usage * 100),
            "glyphs \(atlas.glyphCount)  cell \(metrics.cellWidth)×\(metrics.cellHeight)px @\(Int(metrics.scale))x",
            String(format: "shader compile %.1f ms", context.shaderCompileMs),
        ]
        let m = metrics
        let maxLen = lines.map(\.count).max() ?? 0
        let pad = m.cellWidth
        let w = maxLen * m.cellWidth + 2 * pad
        let h = lines.count * m.cellHeight + pad
        let x0 = viewport.w - w - pad
        let y0 = Int(40 * m.scale)
        appendRect(&overlayRects, x0, y0, w, h, RGB(0, 0, 0).packed(alpha: 200))
        let color = RGB(hex: 0x9EE493).packed()
        for (i, line) in lines.enumerated() {
            var x = x0 + pad
            let y = y0 + pad / 2 + i * m.cellHeight + m.baseline
            for ch in line {
                let scalar = ch.unicodeScalars.first!.value
                let e = atlas.entry(scalar: scalar, text: String(ch), variant: .regular, span: 1)
                if !e.isEmpty {
                    overlayGlyphs.append(GlyphInstance(
                        x: Int16(clamping: x + Int(e.offsetX)), y: Int16(clamping: y + Int(e.offsetY)),
                        w: e.width, h: e.height, atlasX: e.atlasX, atlasY: e.atlasY, color: color, flags: 0))
                }
                x += m.cellWidth
            }
        }
    }
}

/// Frame timings, written from the GPU completion handler (a background thread)
/// and read on the main thread.
final class Timings: Sendable {
    struct Values { var cpuMs = 0.0, gpuMs = 0.0, instances = 0 }
    private let values = Mutex(Values())

    func recordGPU(ms: Double) { values.withLock { $0.gpuMs = ms } }
    func recordCPU(ms: Double, instances: Int) {
        values.withLock { $0.cpuMs = ms; $0.instances = instances }
    }
    func snapshot() -> Values { values.withLock { $0 } }
}

extension Duration {
    var milliseconds: Double {
        Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15
    }
}
