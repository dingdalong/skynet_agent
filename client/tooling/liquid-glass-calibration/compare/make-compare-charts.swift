import AppKit
import CoreGraphics
import ImageIO

// Generates 3 explicit CGColorSpace.sRGB 2560x1600 (2x Retina) stress charts designed so that
// BOTH wide (1280x800, with 72px traffic-light inset) and narrow (430x800, center-cropped cover)
// topbar capsules AND the bottom 3-icon Dock straddle high-contrast features directly.
//
// Coordinate mapping reminder (background-size: cover, background-position: center):
// - Wide 1280x800 viewport shows full 1280x800 pt (x: 0..1280, y: 0..800):
//     * Left topbar [搜索 ⌘K]: x ≈ 88..210, y ≈ 8..44
//     * Right topbar [后台 示例用户]: x ≈ 1080..1264, y ≈ 8..44
//     * Dock (3 icons): x ≈ 522..758, y ≈ 688..780
// - Narrow 430x800 viewport shows horizontal center x: 425..855 of the 1280x800 chart:
//     * Left topbar [search icon]: viewport x ≈ 12..48 -> chart x ≈ 437..473, y ≈ 8..44
//     * Right topbar [后台 示例用户]: viewport x ≈ 235..418 -> chart x ≈ 660..843, y ≈ 8..44
//     * Dock (3 icons): viewport x ≈ 101..329 -> chart x ≈ 526..754, y ≈ 688..780

let W = 2560
let H = 1600
let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

func pxRect(_ x: CGFloat, _ yTop: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
    CGRect(x: x * 2, y: CGFloat(H) - (yTop + h) * 2, width: w * 2, height: h * 2)
}

func pxPt(_ x: CGFloat, _ yTop: CGFloat) -> CGPoint {
    CGPoint(x: x * 2, y: CGFloat(H) - yTop * 2)
}

func srgbColor(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
    CGColor(colorSpace: sRGB, components: [r, g, b, a])!
}

func srgbGray(_ v: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
    srgbColor(v, v, v, a)
}

func makeSRGBContext() -> CGContext {
    CGContext(
        data: nil,
        width: W,
        height: H,
        bitsPerComponent: 8,
        bytesPerRow: W * 4,
        space: sRGB,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
}

func saveSRGBPNG(_ ctx: CGContext, _ path: String) {
    let cg = ctx.makeImage()!
    let url = URL(fileURLWithPath: path)
    let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, cg, nil)
    CGImageDestinationFinalize(dest)
    print("Wrote sRGB stress chart \(path) (\(cg.width)x\(cg.height))")
}

func drawTextSRGB(
    _ ctx: CGContext,
    _ text: String,
    at x: CGFloat,
    _ yTop: CGFloat,
    sizePt: CGFloat,
    weight: NSFont.Weight,
    r: CGFloat,
    g: CGFloat,
    b: CGFloat
) {
    let nsColor = NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
    let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: sizePt * 2, weight: weight),
        .foregroundColor: nsColor,
    ]
    let gctx = NSGraphicsContext(cgContext: ctx, flipped: false)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = gctx
    let s = text as NSString
    let sz = s.size(withAttributes: attrs)
    s.draw(at: NSPoint(x: x * 2, y: CGFloat(H) - yTop * 2 - sz.height), withAttributes: attrs)
    NSGraphicsContext.restoreGraphicsState()
}

// MARK: - Stress 1: Sharp Black/White Hard Split Across Every Topbar Pill & Dock
func buildBWSplit(_ outPath: String) {
    let ctx = makeSRGBContext()
    // Base neutral mid-canvas in the middle body band
    ctx.setFillColor(srgbGray(0.50))
    ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))

    // Topbar band (yTop 0..120): vertical hard B/W boundaries positioned right through:
    //   - Wide left [搜索 ⌘K]: split at x = 152 (left black, right white)
    //   - Narrow left [icon]: split at x = 456 (left white, right black)
    //   - Narrow right [后台 示例用户]: split at x = 760 (left black, right white)
    //   - Wide right [后台 示例用户]: split at x = 1165 (left white, right black)
    // Plus a horizontal B/W flip at yTop = 26 right through the middle of the 32..36px pills!
    let splits: [CGFloat] = [0, 152, 320, 456, 610, 760, 980, 1165, 1280]
    for i in 0..<(splits.count - 1) {
        let x0 = splits[i]
        let x1 = splits[i + 1]
        let topIsDark = (i % 2 == 0)
        // Upper half of topbar band (y: 0..26)
        ctx.setFillColor(srgbGray(topIsDark ? 0.0 : 1.0))
        ctx.fill(pxRect(x0, 0, x1 - x0, 26))
        // Lower half (y: 26..120): keep vertical hard split on primary left/right zones,
        // and add a 2-quadrant checker flip on right-side zones so text crosses both vertical & horizontal edges.
        let flipBottom = (i == 5 || i == 6 || i == 7)
        let botIsDark = flipBottom ? !topIsDark : topIsDark
        ctx.setFillColor(srgbGray(botIsDark ? 0.0 : 1.0))
        ctx.fill(pxRect(x0, 26, x1 - x0, 94))
    }

    // Middle band (yTop 120..620): clean half-black / half-white split at x = 640
    ctx.setFillColor(srgbGray(0.0))
    ctx.fill(pxRect(0, 120, 640, 500))
    ctx.setFillColor(srgbGray(1.0))
    ctx.fill(pxRect(640, 120, 640, 500))

    // Dock band (yTop 620..800): vertical hard B/W split at x = 640 (exact center of 3-icon Dock)
    // plus horizontal flip at yTop = 734 (exact vertical center of 92pt Dock at y ≈ 688..780)
    ctx.setFillColor(srgbGray(0.0))
    ctx.fill(pxRect(0, 620, 640, 114))
    ctx.setFillColor(srgbGray(1.0))
    ctx.fill(pxRect(640, 620, 640, 114))
    ctx.setFillColor(srgbGray(1.0))
    ctx.fill(pxRect(0, 734, 640, 66))
    ctx.setFillColor(srgbGray(0.0))
    ctx.fill(pxRect(640, 734, 640, 66))

    saveSRGBPNG(ctx, outPath)
}

// MARK: - Stress 2: High-Frequency Grid + High-Contrast Diagonals Covering Topbar & Dock
func buildGrid(_ outPath: String) {
    let ctx = makeSRGBContext()

    func drawGridZone(x0: CGFloat, y0: CGFloat, w: CGFloat, h: CGFloat, dark: Bool, pitch: CGFloat) {
        ctx.saveGState()
        ctx.clip(to: pxRect(x0, y0, w, h))
        ctx.setFillColor(dark ? srgbColor(0.06, 0.07, 0.09) : srgbColor(0.97, 0.97, 0.98))
        ctx.fill(pxRect(x0, y0, w, h))

        // Fine grid
        ctx.setStrokeColor(dark ? srgbColor(0.88, 0.90, 0.95, 0.72) : srgbColor(0.10, 0.12, 0.16, 0.72))
        ctx.setLineWidth(1.5)
        var gx = x0
        while gx <= x0 + w {
            ctx.move(to: pxPt(gx, y0))
            ctx.addLine(to: pxPt(gx, y0 + h))
            gx += pitch
        }
        var gy = y0
        while gy <= y0 + h {
            ctx.move(to: pxPt(x0, gy))
            ctx.addLine(to: pxPt(x0 + w, gy))
            gy += pitch
        }
        ctx.strokePath()

        // Major 4x lines
        ctx.setStrokeColor(dark ? srgbColor(1.0, 1.0, 1.0, 0.92) : srgbColor(0.05, 0.06, 0.08, 0.92))
        ctx.setLineWidth(3.0)
        gx = x0
        while gx <= x0 + w {
            ctx.move(to: pxPt(gx, y0))
            ctx.addLine(to: pxPt(gx, y0 + h))
            gx += pitch * 4
        }
        gy = y0
        while gy <= y0 + h {
            ctx.move(to: pxPt(x0, gy))
            ctx.addLine(to: pxPt(x0 + w, gy))
            gy += pitch * 4
        }
        ctx.strokePath()

        // High-contrast 45-degree colored diagonals to expose bevel refraction & chromatic shift
        ctx.setStrokeColor(dark ? srgbColor(0.18, 0.92, 0.72, 0.95) : srgbColor(0.90, 0.16, 0.24, 0.95))
        ctx.setLineWidth(3.5)
        var d: CGFloat = -h
        while d <= w + h {
            ctx.move(to: pxPt(x0 + d, y0 + h))
            ctx.addLine(to: pxPt(x0 + d + h, y0))
            d += 24
        }
        ctx.strokePath()
        ctx.restoreGState()
    }

    // Topbar full strip (y: 0..140): alternating light/dark fine 8pt grid so every pill crosses crisp geometry
    drawGridZone(x0: 0, y0: 0, w: 320, h: 140, dark: false, pitch: 8)
    drawGridZone(x0: 320, y0: 0, w: 320, h: 140, dark: true, pitch: 8)
    drawGridZone(x0: 640, y0: 0, w: 320, h: 140, dark: false, pitch: 8)
    drawGridZone(x0: 960, y0: 0, w: 320, h: 140, dark: true, pitch: 8)

    // Middle body (y: 140..620)
    drawGridZone(x0: 0, y0: 140, w: 640, h: 480, dark: true, pitch: 16)
    drawGridZone(x0: 640, y0: 140, w: 640, h: 480, dark: false, pitch: 16)

    // Dock full strip (y: 620..800): dark left / light right split right across Dock center
    drawGridZone(x0: 0, y0: 620, w: 640, h: 180, dark: true, pitch: 12)
    drawGridZone(x0: 640, y0: 620, w: 640, h: 180, dark: false, pitch: 12)

    saveSRGBPNG(ctx, outPath)
}

// MARK: - Stress 3: Dense High-Contrast Text Directly Behind Topbar & Dock
func buildDenseText(_ outPath: String) {
    let ctx = makeSRGBContext()

    // Alternate light/dark quadrants across both wide and narrow pill locations
    // Topbar strip (y: 0..160): light on left-half of wide/narrow, dark on right-half
    ctx.setFillColor(srgbColor(0.98, 0.98, 0.99))
    ctx.fill(pxRect(0, 0, 320, 160))
    ctx.setFillColor(srgbColor(0.06, 0.07, 0.09))
    ctx.fill(pxRect(320, 0, 320, 160))
    ctx.setFillColor(srgbColor(0.98, 0.98, 0.99))
    ctx.fill(pxRect(640, 0, 320, 160))
    ctx.setFillColor(srgbColor(0.06, 0.07, 0.09))
    ctx.fill(pxRect(960, 0, 320, 160))

    // Middle strip (y: 160..620)
    ctx.setFillColor(srgbColor(0.96, 0.96, 0.97))
    ctx.fill(pxRect(0, 160, 640, 460))
    ctx.setFillColor(srgbColor(0.08, 0.09, 0.11))
    ctx.fill(pxRect(640, 160, 640, 460))

    // Dock strip (y: 620..800)
    ctx.setFillColor(srgbColor(0.98, 0.98, 0.99))
    ctx.fill(pxRect(0, 620, 640, 180))
    ctx.setFillColor(srgbColor(0.06, 0.07, 0.09))
    ctx.fill(pxRect(640, 620, 640, 180))

    let sampleA = "搜索 ⌘K 后台应用 示例用户 液态玻璃密集正文可读性压力测试 LiquidGlass 0123456789 AaBbCcDdEeFfGgHhIiJjKkLlMmNnOoPpQqRrSsTtUuVvWwXxYyZz"
    let sampleB = "12pt 细笔画高密度干扰 ⌘K 搜索 后台 示例用户 Contrast Legibility Stress 9876543210 汉字排版与图标叠底穿透检测"

    func fillDenseTextBand(x0: CGFloat, y0: CGFloat, w: CGFloat, h: CGFloat, darkBg: Bool) {
        ctx.saveGState()
        ctx.clip(to: pxRect(x0, y0, w, h))
        let fg: CGFloat = darkBg ? 0.96 : 0.05
        var y = y0 + 2
        var row = 0
        while y < y0 + h {
            let sz: CGFloat = (row % 3 == 0) ? 10 : ((row % 3 == 1) ? 12 : 14)
            let weight: NSFont.Weight = (row % 2 == 0) ? .semibold : .regular
            let line = (row % 2 == 0) ? sampleA : sampleB
            drawTextSRGB(ctx, line, at: x0 + 4, y, sizePt: sz, weight: weight, r: fg, g: fg, b: fg)
            y += sz + 4
            row += 1
        }
        ctx.restoreGState()
    }

    // Fill topbar band across all 4 columns (covering wide & narrow left/right pills)
    fillDenseTextBand(x0: 0, y0: 0, w: 320, h: 160, darkBg: false)
    fillDenseTextBand(x0: 320, y0: 0, w: 320, h: 160, darkBg: true)
    fillDenseTextBand(x0: 640, y0: 0, w: 320, h: 160, darkBg: false)
    fillDenseTextBand(x0: 960, y0: 0, w: 320, h: 160, darkBg: true)

    // Fill middle & dock bands
    fillDenseTextBand(x0: 0, y0: 160, w: 640, h: 460, darkBg: false)
    fillDenseTextBand(x0: 640, y0: 160, w: 640, h: 460, darkBg: true)
    fillDenseTextBand(x0: 0, y0: 620, w: 640, h: 180, darkBg: false)
    fillDenseTextBand(x0: 640, y0: 620, w: 640, h: 180, darkBg: true)

    saveSRGBPNG(ctx, outPath)
}

// MARK: - Optics 1: Non-Repeating Single Diagonal + Coordinate Color Bands + Grayscale/Chroma Ramp
func buildOpticsRamp(_ outPath: String) {
    let ctx = makeSRGBContext()
    // Clean neutral slate base
    ctx.setFillColor(srgbColor(0.10, 0.12, 0.16))
    ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))

    // Helper: draw unique-color vertical coordinate ticks (non-repeating hues across a band)
    func drawCoordTicks(x0: CGFloat, y0: CGFloat, w: CGFloat, h: CGFloat, step: CGFloat) {
        ctx.saveGState()
        ctx.clip(to: pxRect(x0, y0, w, h))
        let tickColors: [(CGFloat, CGFloat, CGFloat)] = [
            (0.95, 0.25, 0.25), (0.95, 0.62, 0.15), (0.92, 0.88, 0.20),
            (0.22, 0.85, 0.42), (0.16, 0.82, 0.88), (0.28, 0.52, 0.98),
            (0.68, 0.35, 0.96), (0.94, 0.30, 0.72),
        ]
        var x = x0 + step * 0.5
        var idx = 0
        while x < x0 + w {
            let c = tickColors[idx % tickColors.count]
            ctx.setStrokeColor(srgbColor(c.0, c.1, c.2, 0.45))
            ctx.setLineWidth(2.0)
            ctx.move(to: pxPt(x, y0))
            ctx.addLine(to: pxPt(x, y0 + h))
            ctx.strokePath()
            x += step
            idx += 1
        }
        ctx.restoreGState()
    }

    // Helper: draw calibrated grayscale + saturated sRGB color patches
    func drawColorPatches(x0: CGFloat, y0: CGFloat, w: CGFloat, h: CGFloat) {
        let swatches: [(CGFloat, CGFloat, CGFloat)] = [
            (0.0, 0.0, 0.0),                         // Pure black (0)
            (64.0 / 255.0, 64.0 / 255.0, 64.0 / 255.0),     // 25% gray
            (128.0 / 255.0, 128.0 / 255.0, 128.0 / 255.0),  // 50% gray
            (191.0 / 255.0, 191.0 / 255.0, 191.0 / 255.0),  // 75% gray
            (1.0, 1.0, 1.0),                         // Pure white (255)
            (235.0 / 255.0, 30.0 / 255.0, 45.0 / 255.0),    // Saturated red
            (20.0 / 255.0, 195.0 / 255.0, 80.0 / 255.0),    // Saturated green
            (25.0 / 255.0, 95.0 / 255.0, 245.0 / 255.0),    // Saturated blue
            (245.0 / 255.0, 165.0 / 255.0, 20.0 / 255.0),   // Saturated amber
        ]
        let sw = w / CGFloat(swatches.count)
        for (idx, c) in swatches.enumerated() {
            ctx.setFillColor(srgbColor(c.0, c.1, c.2))
            ctx.fill(pxRect(x0 + CGFloat(idx) * sw, y0, sw + 0.5, h))
        }
    }

    // 1. Topbar band (y: 0..140)
    // Wide left pill (x ≈ 88..210, y ≈ 10..42): dark backdrop + single isolated 45-deg bright red diagonal
    ctx.setFillColor(srgbColor(0.08, 0.09, 0.12))
    ctx.fill(pxRect(0, 0, 320, 140))
    ctx.saveGState()
    ctx.clip(to: pxRect(0, 0, 320, 140))
    ctx.setStrokeColor(srgbColor(0.96, 0.18, 0.22))
    ctx.setLineWidth(4.0) // 2 CSS px at 2x
    // Single isolated diagonal passing through (150, 26) at 45 degrees: y_top = 26 - (x - 150)
    ctx.move(to: pxPt(150 - 90, 26 + 90))
    ctx.addLine(to: pxPt(150 + 90, 26 - 90))
    ctx.strokePath()
    // Second non-overlapping isolated horizontal reference line at y = 26 (left side only, x < 106)
    ctx.setStrokeColor(srgbColor(0.18, 0.90, 0.80))
    ctx.setLineWidth(3.0)
    ctx.move(to: pxPt(60, 26))
    ctx.addLine(to: pxPt(110, 26))
    ctx.strokePath()
    ctx.restoreGState()

    // Narrow left pill zone (chart x ≈ 437..473): isolated 45-deg red diagonal through (455, 26)
    ctx.setFillColor(srgbColor(0.08, 0.09, 0.12))
    ctx.fill(pxRect(320, 0, 320, 140))
    ctx.saveGState()
    ctx.clip(to: pxRect(320, 0, 320, 140))
    ctx.setStrokeColor(srgbColor(0.96, 0.18, 0.22))
    ctx.setLineWidth(4.0)
    ctx.move(to: pxPt(455 - 80, 26 + 80))
    ctx.addLine(to: pxPt(455 + 80, 26 - 80))
    ctx.strokePath()
    ctx.restoreGState()

    // Narrow right pill zone (chart x ≈ 660..843): grayscale + saturated color patches
    drawColorPatches(x0: 650, y0: 0, w: 207, h: 140)
    // Wide right pill zone (chart x ≈ 1080..1264): grayscale + saturated color patches
    drawColorPatches(x0: 1065, y0: 0, w: 207, h: 140)

    // 2. Middle body (y: 140..620): continuous horizontal luminance ramp + coordinate color ticks
    // Useful for intermediate pill heights (30px / 44px / 64px) and naked-background alignment checks.
    for step in 0..<256 {
        let v = CGFloat(step) / 255.0
        ctx.setFillColor(srgbGray(v))
        let x0 = CGFloat(step) * (1280.0 / 256.0)
        ctx.fill(pxRect(x0, 140, 1280.0 / 256.0 + 0.5, 240))
    }
    ctx.setFillColor(srgbColor(0.10, 0.12, 0.16))
    ctx.fill(pxRect(0, 380, 1280, 240))
    drawCoordTicks(x0: 0, y0: 380, w: 1280, h: 240, step: 24)
    // Isolated 45-degree diagonal across middle band for multi-height refraction bench
    ctx.saveGState()
    ctx.clip(to: pxRect(0, 380, 1280, 240))
    ctx.setStrokeColor(srgbColor(0.96, 0.20, 0.24))
    ctx.setLineWidth(4.0)
    ctx.move(to: pxPt(640 - 160, 500 + 160))
    ctx.addLine(to: pxPt(640 + 160, 500 - 160))
    ctx.strokePath()
    ctx.restoreGState()

    // 3. Dock band (y: 620..800, Dock wide x ≈ 522..758, y ≈ 688..780):
    // Left half (x: 0..640): dark backdrop + single isolated 45-deg cyan diagonal through straight edges at (586, 734)
    // plus a single warm gold diagonal crossing the top-left Dock corner at (532, 698).
    ctx.setFillColor(srgbColor(0.06, 0.08, 0.11))
    ctx.fill(pxRect(0, 620, 640, 180))
    ctx.saveGState()
    ctx.clip(to: pxRect(0, 620, 640, 180))
    // Straight-edge isolated cyan diagonal (x=586 at y=734 -> top edge y=688 at x=632? Keep well inside x<630!)
    // Center at (578, 734): at y=688 -> x=624 (left of 640 split!), at y=780 -> x=532.
    ctx.setStrokeColor(srgbColor(0.10, 0.94, 0.78))
    ctx.setLineWidth(5.0) // 2.5 CSS px at 2x
    ctx.move(to: pxPt(578 - 100, 734 + 100))
    ctx.addLine(to: pxPt(578 + 100, 734 - 100))
    ctx.strokePath()
    // Corner-crossing amber line (top-left corner of Dock around x=522..550, y=688..716)
    ctx.setStrokeColor(srgbColor(0.98, 0.68, 0.14))
    ctx.setLineWidth(4.0)
    ctx.move(to: pxPt(500, 725))
    ctx.addLine(to: pxPt(558, 667))
    ctx.strokePath()
    ctx.restoreGState()

    // Right half (x: 640..1280): grayscale + saturated color patches aligned behind Dock right half (x=640..758)
    // and white flank background immediately outside Dock right edge (x=758..820) for outer hairline testing!
    drawColorPatches(x0: 640, y0: 620, w: 117, h: 180)
    ctx.setFillColor(srgbGray(1.0))
    ctx.fill(pxRect(757, 620, 123, 180))
    drawCoordTicks(x0: 880, y0: 620, w: 400, h: 180, step: 20)

    saveSRGBPNG(ctx, outPath)
}

// MARK: - Optics 2: Independent Unseen Validation Pattern (Non-Periodic Curves, Off-Angle Lines & Natural Gradients)
func buildOpticsUnseen(_ outPath: String) {
    let ctx = makeSRGBContext()

    // Soft natural diagonal gradient from warm coastal sand-peach to deep twilight indigo
    let colors = [
        srgbColor(0.95, 0.84, 0.72),
        srgbColor(0.76, 0.62, 0.72),
        srgbColor(0.24, 0.36, 0.56),
        srgbColor(0.09, 0.14, 0.24),
    ] as CFArray
    let locations: [CGFloat] = [0.0, 0.35, 0.68, 1.0]
    let grad = CGGradient(colorsSpace: sRGB, colors: colors, locations: locations)!
    ctx.drawLinearGradient(
        grad,
        start: pxPt(0, 0),
        end: pxPt(1280, 800),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )

    // Non-periodic botanical-inspired smooth curves & off-angle (30-deg / 60-deg) strokes across topbar & Dock
    let strokes: [(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)] = [
        // (x0, y0, x1, y1, r, g, b, a, lw)
        (60, 0, 240, 110, 0.12, 0.22, 0.38, 0.85, 3.0),
        (115, 95, 210, 0, 0.90, 0.30, 0.24, 0.82, 2.5),
        (420, 80, 505, 0, 0.10, 0.55, 0.52, 0.85, 3.0),
        (645, 0, 860, 100, 0.96, 0.76, 0.32, 0.80, 3.0),
        (1050, 100, 1280, 0, 0.20, 0.74, 0.92, 0.82, 3.0),
        (1110, 0, 1245, 110, 0.94, 0.42, 0.58, 0.80, 2.5),
        (480, 800, 790, 620, 0.95, 0.82, 0.52, 0.84, 3.5),
        (510, 640, 765, 800, 0.18, 0.82, 0.68, 0.80, 3.0),
    ]
    for st in strokes {
        ctx.setStrokeColor(srgbColor(st.4, st.5, st.6, st.7))
        ctx.setLineWidth(st.8)
        ctx.move(to: pxPt(st.0, st.1))
        ctx.addLine(to: pxPt(st.2, st.3))
        ctx.strokePath()
    }

    // Concentric non-repeating rings positioned behind topbar pills & Dock corners to test curved refraction
    let rings: [(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)] = [
        (170, 32, 22, 0.18, 0.32, 0.54),
        (170, 32, 46, 0.86, 0.36, 0.28),
        (750, 28, 30, 0.14, 0.56, 0.48),
        (1180, 30, 26, 0.92, 0.78, 0.34),
        (552, 718, 36, 0.96, 0.56, 0.26),
        (552, 718, 64, 0.28, 0.78, 0.94),
        (728, 742, 42, 0.92, 0.94, 0.98),
    ]
    for rg in rings {
        ctx.setStrokeColor(srgbColor(rg.3, rg.4, rg.5, 0.78))
        ctx.setLineWidth(3.0)
        let rPx = rg.2 * 2
        let pt = pxPt(rg.0, rg.1)
        ctx.strokeEllipse(in: CGRect(x: pt.x - rPx, y: pt.y - rPx, width: rPx * 2, height: rPx * 2))
    }

    saveSRGBPNG(ctx, outPath)
}

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: make-compare-charts <out_dir>\n", stderr)
    exit(1)
}
let outDir = CommandLine.arguments[1]
buildBWSplit("\(outDir)/stress-bw-split.png")
buildGrid("\(outDir)/stress-grid.png")
buildDenseText("\(outDir)/stress-dense-text.png")
buildOpticsRamp("\(outDir)/optics-ramp.png")
buildOpticsUnseen("\(outDir)/optics-unseen.png")
