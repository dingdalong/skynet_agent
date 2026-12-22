import AppKit
import CoreGraphics
import ImageIO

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
    let ctx = CGContext(
        data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4,
        space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    return ctx
}
func saveSRGBPNG(_ ctx: CGContext, _ path: String) {
    let cg = ctx.makeImage()!
    let url = URL(fileURLWithPath: path)
    let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, cg, nil)
    CGImageDestinationFinalize(dest)
    print("Wrote sRGB PNG \(path) (\(cg.width)x\(cg.height))")
}
func drawTextSRGB(_ ctx: CGContext, _ text: String, at x: CGFloat, _ yTop: CGFloat, sizePt: CGFloat, weight: NSFont.Weight, r: CGFloat, g: CGFloat, b: CGFloat) {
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

// MARK: - Chart 1 (Train): Geometry & Refraction
func buildGeometry(_ outPath: String) {
    let ctx = makeSRGBContext()
    ctx.setFillColor(srgbColor(0.94, 0.94, 0.95))
    ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))

    // Band 1 (yTop 90..300): 8pt & 20pt checker + 12pt/48pt grid + 45deg red diagonals
    ctx.saveGState(); ctx.clip(to: pxRect(0, 90, 480, 210))
    for r in 0..<28 { for c in 0..<62 {
        ctx.setFillColor(((r + c) % 2 == 0) ? srgbGray(0.06) : srgbGray(0.97))
        ctx.fill(pxRect(CGFloat(c) * 8, 90 + CGFloat(r) * 8, 8, 8))
    }}
    ctx.restoreGState()

    ctx.saveGState(); ctx.clip(to: pxRect(480, 90, 160, 210))
    for r in 0..<12 { for c in 0..<9 {
        ctx.setFillColor(((r + c) % 2 == 0) ? srgbGray(0.06) : srgbGray(0.97))
        ctx.fill(pxRect(480 + CGFloat(c) * 20, 90 + CGFloat(r) * 20, 20, 20))
    }}
    ctx.restoreGState()

    ctx.saveGState(); ctx.clip(to: pxRect(640, 90, 640, 210))
    ctx.setFillColor(srgbColor(0.97, 0.97, 0.98))
    ctx.fill(pxRect(640, 90, 640, 210))
    ctx.setStrokeColor(srgbColor(0.72, 0.74, 0.78)); ctx.setLineWidth(1.5)
    var gx: CGFloat = 640; while gx <= 1280 { ctx.move(to: pxPt(gx, 90)); ctx.addLine(to: pxPt(gx, 300)); gx += 12 }
    var gy: CGFloat = 90; while gy <= 300 { ctx.move(to: pxPt(640, gy)); ctx.addLine(to: pxPt(1280, gy)); gy += 12 }
    ctx.strokePath()
    ctx.setStrokeColor(srgbColor(0.14, 0.16, 0.20)); ctx.setLineWidth(3.0)
    gx = 640; while gx <= 1280 { ctx.move(to: pxPt(gx, 90)); ctx.addLine(to: pxPt(gx, 300)); gx += 48 }
    gy = 90; while gy <= 300 { ctx.move(to: pxPt(640, gy)); ctx.addLine(to: pxPt(1280, gy)); gy += 48 }
    ctx.strokePath()
    ctx.setStrokeColor(srgbColor(0.88, 0.16, 0.24, 0.92)); ctx.setLineWidth(3.5)
    var d: CGFloat = -240; while d <= 700 { ctx.move(to: pxPt(640 + d, 300)); ctx.addLine(to: pxPt(640 + d + 210, 90)); d += 28 }
    ctx.strokePath(); ctx.restoreGState()

    // Band 2 (yTop 310..520): Concentric circles (1-slot) + 12pt checker + Dark concentric & 30deg lines (3-slot)
    ctx.saveGState(); ctx.clip(to: pxRect(0, 310, 460, 210))
    ctx.setFillColor(srgbColor(0.96, 0.96, 0.97)); ctx.fill(pxRect(0, 310, 460, 210))
    let c1 = pxPt(290, 406)
    for i in 1...18 {
        let rad = CGFloat(i) * 20
        ctx.setStrokeColor(i % 2 == 0 ? srgbGray(0.08) : srgbColor(0.0, 0.45, 0.92, 0.85))
        ctx.setLineWidth(i % 3 == 0 ? 3.5 : 2.0)
        ctx.strokeEllipse(in: CGRect(x: c1.x - rad, y: c1.y - rad, width: rad * 2, height: rad * 2))
    }
    ctx.setStrokeColor(srgbColor(0.90, 0.20, 0.20, 0.85)); ctx.setLineWidth(2.5)
    ctx.move(to: pxPt(120, 406)); ctx.addLine(to: pxPt(460, 406))
    ctx.move(to: pxPt(290, 310)); ctx.addLine(to: pxPt(290, 520))
    ctx.move(to: pxPt(180, 296)); ctx.addLine(to: pxPt(400, 516))
    ctx.move(to: pxPt(400, 296)); ctx.addLine(to: pxPt(180, 516))
    ctx.strokePath(); ctx.restoreGState()

    ctx.saveGState(); ctx.clip(to: pxRect(460, 310, 180, 210))
    for r in 0..<19 { for c in 0..<16 {
        ctx.setFillColor(((r + c) % 2 == 0) ? srgbGray(0.08) : srgbGray(0.96))
        ctx.fill(pxRect(460 + CGFloat(c) * 12, 310 + CGFloat(r) * 12, 12, 12))
    }}
    ctx.restoreGState()

    ctx.saveGState(); ctx.clip(to: pxRect(640, 310, 640, 210))
    ctx.setFillColor(srgbColor(0.10, 0.11, 0.13)); ctx.fill(pxRect(640, 310, 640, 210))
    let c2 = pxPt(740, 406)
    for i in 1...22 {
        let rad = CGFloat(i) * 22
        ctx.setStrokeColor(i % 2 == 0 ? srgbGray(0.92, 0.92) : srgbColor(0.25, 0.80, 0.98, 0.85))
        ctx.setLineWidth(i % 3 == 0 ? 3.5 : 2.0)
        ctx.strokeEllipse(in: CGRect(x: c2.x - rad, y: c2.y - rad, width: rad * 2, height: rad * 2))
    }
    ctx.setStrokeColor(srgbColor(1.0, 0.78, 0.18, 0.80)); ctx.setLineWidth(2.5)
    var k: CGFloat = -200; while k <= 750 { ctx.move(to: pxPt(640 + k, 520)); ctx.addLine(to: pxPt(640 + k + 340, 310)); k += 32 }
    ctx.strokePath(); ctx.restoreGState()

    // Band 3 (yTop 530..760): 16pt dark/light split grid + opposing diagonals
    ctx.saveGState(); ctx.clip(to: pxRect(0, 530, 640, 230))
    ctx.setFillColor(srgbColor(0.08, 0.09, 0.11)); ctx.fill(pxRect(0, 530, 640, 230))
    ctx.setStrokeColor(srgbColor(0.86, 0.88, 0.92, 0.62)); ctx.setLineWidth(2.0)
    gx = 0; while gx <= 640 { ctx.move(to: pxPt(gx, 530)); ctx.addLine(to: pxPt(gx, 760)); gx += 16 }
    gy = 530; while gy <= 760 { ctx.move(to: pxPt(0, gy)); ctx.addLine(to: pxPt(640, gy)); gy += 16 }
    ctx.strokePath()
    ctx.setStrokeColor(srgbColor(0.20, 0.90, 0.65, 0.92)); ctx.setLineWidth(3.5)
    d = -240; while d <= 700 { ctx.move(to: pxPt(d, 760)); ctx.addLine(to: pxPt(d + 230, 530)); d += 36 }
    ctx.strokePath(); ctx.restoreGState()

    ctx.saveGState(); ctx.clip(to: pxRect(640, 530, 640, 230))
    ctx.setFillColor(srgbGray(0.98)); ctx.fill(pxRect(640, 530, 640, 230))
    ctx.setStrokeColor(srgbColor(0.14, 0.15, 0.18, 0.55)); ctx.setLineWidth(2.0)
    gx = 640; while gx <= 1280 { ctx.move(to: pxPt(gx, 530)); ctx.addLine(to: pxPt(gx, 760)); gx += 16 }
    gy = 530; while gy <= 760 { ctx.move(to: pxPt(640, gy)); ctx.addLine(to: pxPt(1280, gy)); gy += 16 }
    ctx.strokePath()
    ctx.setStrokeColor(srgbColor(0.12, 0.36, 0.96, 0.92)); ctx.setLineWidth(3.5)
    d = -240; while d <= 700 { ctx.move(to: pxPt(640 + d, 530)); ctx.addLine(to: pxPt(640 + d + 230, 760)); d += 36 }
    ctx.strokePath(); ctx.restoreGState()

    saveSRGBPNG(ctx, outPath)
}

// MARK: - Chart 2 (Train Band 1 / Held-out Band 2-3): Color & Text
func buildColorText(_ outPath: String) {
    let ctx = makeSRGBContext()
    ctx.setFillColor(srgbColor(0.95, 0.95, 0.96)); ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
    let palette: [(CGFloat, CGFloat, CGFloat)] = [
        (1.00, 0.18, 0.33), (1.00, 0.58, 0.00), (1.00, 0.82, 0.00),
        (0.18, 0.80, 0.36), (0.00, 0.78, 0.75), (0.00, 0.48, 1.00), (0.69, 0.32, 0.87),
    ]
    ctx.saveGState(); ctx.clip(to: pxRect(0, 90, 640, 210))
    ctx.setFillColor(srgbColor(0.92, 0.92, 0.93)); ctx.fill(pxRect(0, 90, 640, 210))
    for (i, c) in palette.enumerated() { ctx.setFillColor(srgbColor(c.0, c.1, c.2)); ctx.fill(pxRect(300 + CGFloat(i) * 48, 90, 32, 210)) }
    for i in 0..<10 {
        let c = palette[(i * 2) % palette.count]; ctx.setFillColor(srgbColor(c.0, c.1, c.2))
        let cx = 290 + CGFloat(i) * 38, cy: CGFloat = (i % 2 == 0) ? 162 : 230, r: CGFloat = (i % 3 == 0) ? 24 : 14
        ctx.fillEllipse(in: pxRect(cx - r, cy - r, r * 2, r * 2))
    }
    for i in 0..<50 { let c = palette[i % palette.count]; ctx.setFillColor(srgbColor(c.0, c.1, c.2)); ctx.fill(pxRect(CGFloat(i) * 6, 90, 6, 210)) }
    ctx.restoreGState()

    let gradColors = [
        srgbColor(0.00, 0.48, 1.00), srgbColor(0.00, 0.82, 0.72), srgbColor(0.25, 0.82, 0.35),
        srgbColor(1.00, 0.82, 0.00), srgbColor(1.00, 0.42, 0.12), srgbColor(0.95, 0.15, 0.55), srgbColor(0.55, 0.24, 0.92),
    ] as CFArray
    let grad = CGGradient(colorsSpace: sRGB, colors: gradColors, locations: [0, 0.17, 0.33, 0.50, 0.67, 0.83, 1.0])!
    ctx.saveGState(); ctx.clip(to: pxRect(640, 90, 640, 105))
    ctx.drawLinearGradient(grad, start: pxPt(640, 142), end: pxPt(1280, 142), options: []); ctx.restoreGState()

    let blocks: [(CGFloat, CGFloat, CGFloat)] = [
        (0.05, 0.32, 0.92), (1.00, 0.76, 0.04), (0.94, 0.14, 0.28), (0.06, 0.72, 0.45),
        (0.58, 0.20, 0.88), (1.00, 0.46, 0.00), (0.00, 0.74, 0.84), (0.12, 0.14, 0.18),
    ]
    for (i, c) in blocks.enumerated() { ctx.setFillColor(srgbColor(c.0, c.1, c.2)); ctx.fill(pxRect(640 + CGFloat(i) * 80, 195, 80, 105)) }

    ctx.setFillColor(srgbColor(1.00, 0.18, 0.33)); ctx.fill(pxRect(0, 310, 290, 96))
    ctx.setFillColor(srgbColor(0.00, 0.48, 1.00)); ctx.fill(pxRect(290, 310, 170, 96))
    ctx.setFillColor(srgbColor(1.00, 0.82, 0.00)); ctx.fill(pxRect(0, 406, 290, 114))
    ctx.setFillColor(srgbColor(0.16, 0.78, 0.38)); ctx.fill(pxRect(290, 406, 170, 114))

    ctx.saveGState(); ctx.clip(to: pxRect(460, 310, 140, 210))
    for i in 0..<24 { let c = palette[i % palette.count]; ctx.setFillColor(srgbColor(c.0, c.1, c.2)); ctx.fill(pxRect(460 + CGFloat(i) * 6, 310, 6, 210)) }
    ctx.restoreGState()
    for (i, c) in palette.enumerated() { ctx.setFillColor(srgbColor(c.0, c.1, c.2)); ctx.fill(pxRect(600 + CGFloat(i) * 36, 310, 36, 210)) }
    ctx.saveGState(); ctx.clip(to: pxRect(852, 310, 428, 210))
    ctx.drawLinearGradient(grad, start: pxPt(852, 310), end: pxPt(1280, 520), options: []); ctx.restoreGState()

    ctx.setFillColor(srgbColor(0.98, 0.98, 0.99)); ctx.fill(pxRect(0, 530, 640, 230))
    ctx.setFillColor(srgbColor(0.07, 0.08, 0.10)); ctx.fill(pxRect(640, 530, 640, 230))
    let textRows: [(CGFloat, CGFloat, NSFont.Weight, String)] = [
        (582, 9,  .regular,  "9pt 液态玻璃光学细节模糊测试 Liquid Glass Optical Blur Micro Detail 0123456789 AaBbCcDdEeFfGg"),
        (596, 12, .medium,   "12pt 正文阅读与细笔画扩散测试 Liquid Glass Diffusion Check 0123456789 AaBbCcDdEeFf"),
        (614, 16, .medium,   "16pt 清晰度与边缘折射 Liquid Glass Clarity & Refraction 123456"),
        (636, 22, .semibold, "22pt 中号标题折射 Liquid Glass 27 光学"),
        (664, 30, .bold,     "30pt 大字轮廓 Glass 27"),
    ]
    for (y, sz, w, line) in textRows {
        drawTextSRGB(ctx, line, at: 260, y, sizePt: sz, weight: w, r: 0.06, g: 0.06, b: 0.06)
        drawTextSRGB(ctx, line, at: 652, y, sizePt: sz, weight: w, r: 0.96, g: 0.96, b: 0.96)
    }
    saveSRGBPNG(ctx, outPath)
}

// MARK: - Chart 3 (Train): Luminance #FFF / #808080 / #000 & Grayscale Ramps
func buildLuminance(_ outPath: String) {
    let ctx = makeSRGBContext()
    ctx.setFillColor(srgbGray(1.0)); ctx.fill(pxRect(0, 0, 538, 305))
    ctx.setFillColor(srgbGray(0.5)); ctx.fill(pxRect(538, 0, 204, 305))
    ctx.setFillColor(srgbGray(0.0)); ctx.fill(pxRect(742, 0, 538, 305))

    ctx.setFillColor(srgbGray(1.0)); ctx.fill(pxRect(0, 305, 290, 220))
    ctx.setFillColor(srgbGray(0.0)); ctx.fill(pxRect(290, 305, 170, 220))

    let graysTop: [CGFloat] = [1.0, 0.85, 0.50, 0.20, 0.0]
    let graysBot: [CGFloat] = [0.0, 0.20, 0.50, 0.85, 1.0]
    for i in 0..<5 {
        let bx = 460 + CGFloat(i) * 164
        ctx.setFillColor(srgbGray(graysTop[i])); ctx.fill(pxRect(bx, 305, 164, 101))
        ctx.setFillColor(srgbGray(graysBot[i])); ctx.fill(pxRect(bx, 406, 164, 119))
    }

    for i in 0..<9 { ctx.setFillColor(srgbGray(i % 2 == 0 ? 0.0 : 1.0)); ctx.fill(pxRect(CGFloat(i) * 48, 525, 48, 275)) }
    for i in 0..<18 { ctx.setFillColor(srgbGray(i % 2 == 0 ? 0.0 : 1.0)); ctx.fill(pxRect(432 + CGFloat(i) * 12, 525, 12, 275)) }

    ctx.saveGState(); ctx.clip(to: pxRect(640, 525, 640, 275))
    let bwGrad = CGGradient(colorsSpace: sRGB, colors: [srgbGray(0.0), srgbGray(0.5), srgbGray(1.0)] as CFArray, locations: [0.0, 0.5, 1.0])!
    ctx.drawLinearGradient(bwGrad, start: pxPt(640, 660), end: pxPt(1280, 660), options: [])
    ctx.restoreGState()
    saveSRGBPNG(ctx, outPath)
}

// MARK: - Chart 4 (STRICTLY HELD-OUT VALIDATION): Unseen Hues, Unseen Angles/Frequencies, Unseen Positions & 5-slot Size
func buildValidation(_ outPath: String) {
    let ctx = makeSRGBContext()
    ctx.setFillColor(srgbColor(0.90, 0.91, 0.93)); ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))

    // Band 1 (yTop 90..300, crossed by unseen 5-slot 392x92 at x=444..836):
    // Unseen 14pt checkerboard + 60-deg & 15-deg oblique grid on warm cream / deep navy split
    ctx.saveGState(); ctx.clip(to: pxRect(0, 90, 560, 210))
    for r in 0..<16 { for c in 0..<41 {
        ctx.setFillColor(((r + c) % 2 == 0) ? srgbColor(0.11, 0.14, 0.22) : srgbColor(0.98, 0.95, 0.88))
        ctx.fill(pxRect(CGFloat(c) * 14, 90 + CGFloat(r) * 14, 14, 14))
    }}
    ctx.restoreGState()

    ctx.saveGState(); ctx.clip(to: pxRect(560, 90, 720, 210))
    ctx.setFillColor(srgbColor(0.10, 0.13, 0.19)); ctx.fill(pxRect(560, 90, 720, 210))
    // 60-deg coral lines + 15-deg mint lines
    ctx.setStrokeColor(srgbColor(1.0, 0.44, 0.36, 0.92)); ctx.setLineWidth(3.0)
    var dx: CGFloat = -200; while dx <= 800 { ctx.move(to: pxPt(560 + dx, 300)); ctx.addLine(to: pxPt(560 + dx + 121, 90)); dx += 22 }
    ctx.strokePath()
    ctx.setStrokeColor(srgbColor(0.32, 0.92, 0.78, 0.85)); ctx.setLineWidth(2.2)
    var dy: CGFloat = -160; while dy <= 340 { ctx.move(to: pxPt(560, 90 + dy)); ctx.addLine(to: pxPt(1280, 90 + dy + 193)); dy += 20 }
    ctx.strokePath(); ctx.restoreGState()

    // Band 2 (yTop 310..520, crossed by unseen 1-slot at x=240 AND shifted 3-slot at x=580..828):
    // Left (under 1-slot): Unseen 45-degree diagonal Black/White sharp split + concentric olive/rose rings
    ctx.saveGState(); ctx.clip(to: pxRect(0, 310, 460, 210))
    ctx.setFillColor(srgbGray(0.98)); ctx.fill(pxRect(0, 310, 460, 210))
    ctx.setFillColor(srgbGray(0.04))
    ctx.move(to: pxPt(185, 520)); ctx.addLine(to: pxPt(395, 310)); ctx.addLine(to: pxPt(460, 310)); ctx.addLine(to: pxPt(460, 520)); ctx.closePath(); ctx.fillPath()
    ctx.restoreGState()

    // Right (under shifted 3-slot x=580..828): Unseen muted/earth + jewel-tone color blocks & gradient (terracotta, teal, indigo, ochre, sage, plum)
    let unseenHues: [(CGFloat, CGFloat, CGFloat)] = [
        (0.84, 0.36, 0.28), (0.14, 0.56, 0.54), (0.24, 0.22, 0.62),
        (0.88, 0.68, 0.22), (0.32, 0.52, 0.34), (0.58, 0.20, 0.44),
    ]
    for (i, c) in unseenHues.enumerated() {
        ctx.setFillColor(srgbColor(c.0, c.1, c.2))
        ctx.fill(pxRect(460 + CGFloat(i) * 76, 310, 76, 105))
    }
    ctx.saveGState(); ctx.clip(to: pxRect(460, 415, 820, 105))
    let g2 = CGGradient(
        colorsSpace: sRGB,
        colors: [srgbColor(0.12, 0.18, 0.34), srgbColor(0.84, 0.36, 0.28), srgbColor(0.95, 0.82, 0.46), srgbColor(0.20, 0.62, 0.56)] as CFArray,
        locations: [0.0, 0.35, 0.70, 1.0]
    )!
    ctx.drawLinearGradient(g2, start: pxPt(460, 468), end: pxPt(1280, 468), options: []); ctx.restoreGState()

    // Band 3 (yTop 530..760, crossed by unseen lower 5-slot 392x92 at x=444..836):
    // Mid-gray #606060 / Warm light #ECE8DF / Deep slate #1A222E 3-way split + unseen 10pt/14pt/20pt text
    ctx.setFillColor(srgbGray(0.38)); ctx.fill(pxRect(0, 530, 570, 230))
    ctx.setFillColor(srgbColor(0.93, 0.91, 0.87)); ctx.fill(pxRect(570, 530, 140, 230))
    ctx.setFillColor(srgbColor(0.10, 0.13, 0.18)); ctx.fill(pxRect(710, 530, 570, 230))
    drawTextSRGB(ctx, "10pt 独立验证集 Out-of-Sample Optical Validation 2026", at: 430, 586, sizePt: 10, weight: .regular, r: 0.96, g: 0.96, b: 0.96)
    drawTextSRGB(ctx, "14pt 未参与拟合的颜色与尺寸泛化检测 Held-Out Generalization", at: 430, 606, sizePt: 14, weight: .medium, r: 0.96, g: 0.96, b: 0.96)
    drawTextSRGB(ctx, "20pt 泛化验证 Liquid Glass Check", at: 430, 632, sizePt: 20, weight: .semibold, r: 0.12, g: 0.14, b: 0.18)
    saveSRGBPNG(ctx, outPath)
}

let dir = CommandLine.arguments[1]
buildGeometry("\(dir)/chart-geometry.png")
buildColorText("\(dir)/chart-color-text.png")
buildLuminance("\(dir)/chart-luminance.png")
buildValidation("\(dir)/chart-validation.png")
