import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct RGBImage {
    let w: Int
    let h: Int
    let data: [UInt8]

    func rgb(_ x: Int, _ y: Int) -> (Double, Double, Double) {
        let cx = max(0, min(w - 1, x))
        let cy = max(0, min(h - 1, y))
        let o = (cy * w + cx) * 4
        return (Double(data[o]), Double(data[o + 1]), Double(data[o + 2]))
    }

    func lum(_ x: Int, _ y: Int) -> Double {
        let (r, g, b) = rgb(x, y)
        return 0.2126 * r + 0.7152 * g + 0.0722 * b
    }
}

func loadImage(_ path: String) -> (CGImage, RGBImage) {
    let url = URL(fileURLWithPath: path)
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
        fatalError("Cannot load \(path)")
    }
    let w = cg.width, h = cg.height
    var buf = [UInt8](repeating: 0, count: w * h * 4)
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    return (cg, RGBImage(w: w, h: h, data: buf))
}

func savePNG(_ cg: CGImage, to path: String) {
    let url = URL(fileURLWithPath: path)
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, cg, nil)
    CGImageDestinationFinalize(dest)
}

func makeCtx(_ w: Int, _ h: Int) -> CGContext {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.interpolationQuality = .high
    return ctx
}

func drawText(_ ctx: CGContext, _ text: String, x: CGFloat, yTop: CGFloat, canvasH: Int, size: CGFloat, bold: Bool = false, color: NSColor = .white) {
    let gc = NSGraphicsContext(cgContext: ctx, flipped: false)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = gc
    let font = bold ? NSFont.systemFont(ofSize: size, weight: .semibold) : NSFont.systemFont(ofSize: size, weight: .regular)
    let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
    let str = NSAttributedString(string: text, attributes: attrs)
    let sz = str.size()
    str.draw(at: NSPoint(x: x, y: CGFloat(canvasH) - yTop - sz.height))
    NSGraphicsContext.restoreGraphicsState()
}

func drawCropped(_ ctx: CGContext, _ src: CGImage, cropTopPx: CGRect, dstTopPx: CGRect, canvasH: Int) {
    guard let sub = src.cropping(to: cropTopPx) else { return }
    let dstCG = CGRect(
        x: dstTopPx.origin.x,
        y: CGFloat(canvasH) - dstTopPx.origin.y - dstTopPx.height,
        width: dstTopPx.width,
        height: dstTopPx.height
    )
    ctx.draw(sub, in: dstCG)
}

func heatColor(_ mae: Double, maxVal: Double = 65.0) -> (UInt8, UInt8, UInt8) {
    let t = max(0.0, min(1.0, mae / maxVal))
    let stops: [(Double, Double, Double, Double)] = [
        (0.00, 12, 16, 38),
        (0.22, 82, 24, 124),
        (0.48, 188, 52, 84),
        (0.76, 244, 146, 36),
        (1.00, 252, 248, 172),
    ]
    for i in 0..<(stops.count - 1) {
        let a = stops[i], b = stops[i + 1]
        if t <= b.0 {
            let f = (t - a.0) / max(b.0 - a.0, 1e-6)
            return (
                UInt8(round(a.1 + (b.1 - a.1) * f)),
                UInt8(round(a.2 + (b.2 - a.2) * f)),
                UInt8(round(a.3 + (b.3 - a.3) * f))
            )
        }
    }
    return (252, 248, 172)
}

func makeHeatmapCG(a: RGBImage, b: RGBImage, cropTopPx: CGRect) -> (CGImage, Double) {
    let sx = Int(cropTopPx.origin.x), sy = Int(cropTopPx.origin.y)
    let cw = Int(cropTopPx.width), ch = Int(cropTopPx.height)
    var out = [UInt8](repeating: 255, count: cw * ch * 4)
    var errSum = 0.0
    for y in 0..<ch {
        for x in 0..<cw {
            let (r1, g1, b1) = a.rgb(sx + x, sy + y)
            let (r2, g2, b2) = b.rgb(sx + x, sy + y)
            let e = (abs(r1 - r2) + abs(g1 - g2) + abs(b1 - b2)) / 3.0
            errSum += e
            let (hr, hg, hb) = heatColor(e, maxVal: 65.0)
            let o = (y * cw + x) * 4
            out[o] = hr; out[o + 1] = hg; out[o + 2] = hb; out[o + 3] = 255
        }
    }
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let provider = CGDataProvider(data: Data(out) as CFData)!
    let cg = CGImage(
        width: cw, height: ch, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: cw * 4,
        space: cs, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
    )!
    return (cg, errSum / Double(cw * ch))
}

func build3ColSheet(
    title: String,
    subtitle: String,
    colLabels: [(String, NSColor)],
    imgs: [CGImage],
    rows: [(label: String, cropPt: CGRect)],
    outPath: String
) {
    let dpr: CGFloat = 2
    let margin: CGFloat = 44
    let colGap: CGFloat = 28
    let rowGap: CGFloat = 56
    let headerH: CGFloat = 136
    let colW: CGFloat = 860
    let totalW = Int(margin * 2 + colW * 3 + colGap * 2)

    var rowHeights: [CGFloat] = []
    for r in rows {
        rowHeights.append(round(colW * (r.cropPt.height / r.cropPt.width)))
    }
    let totalH = Int(headerH + rowHeights.reduce(0, +) + CGFloat(rows.count) * rowGap + margin)
    let ctx = makeCtx(totalW, totalH)

    ctx.setFillColor(CGColor(srgbRed: 0.09, green: 0.10, blue: 0.12, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: totalW, height: totalH))

    drawText(ctx, title, x: margin, yTop: 26, canvasH: totalH, size: 30, bold: true, color: .white)
    drawText(ctx, subtitle, x: margin, yTop: 66, canvasH: totalH, size: 17, color: NSColor(white: 0.72, alpha: 1))

    for (ci, (ct, col)) in colLabels.enumerated() {
        let x = margin + CGFloat(ci) * (colW + colGap)
        drawText(ctx, ct, x: x, yTop: 102, canvasH: totalH, size: 19, bold: true, color: col)
    }

    var curY = headerH
    for (ri, r) in rows.enumerated() {
        let rh = rowHeights[ri]
        drawText(ctx, r.label, x: margin, yTop: curY, canvasH: totalH, size: 17, bold: true, color: NSColor(white: 0.88, alpha: 1))
        let imgY = curY + 28
        let cropPx = CGRect(x: r.cropPt.origin.x * dpr, y: r.cropPt.origin.y * dpr, width: r.cropPt.width * dpr, height: r.cropPt.height * dpr)
        for (ci, cg) in imgs.enumerated() {
            let x = margin + CGFloat(ci) * (colW + colGap)
            drawCropped(ctx, cg, cropTopPx: cropPx, dstTopPx: CGRect(x: x, y: imgY, width: colW, height: rh), canvasH: totalH)
            ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.14))
            ctx.setLineWidth(1.5)
            ctx.stroke(CGRect(x: x, y: CGFloat(totalH) - imgY - rh, width: colW, height: rh))
        }
        curY += rh + rowGap
    }
    savePNG(ctx.makeImage()!, to: outPath)
    print("[VIS] Saved \(outPath)")
}

func buildHeatmapR2vsS1(dir: String) {
    let pairs: [(title: String, tag: String, nat: String, r2: String, s1: String, cropPt: CGRect)] = [
        ("TRAIN · Luminance #FFF / #808080 / #000 (8-slot)", "TRAIN", "srgb-native-luminance-light.png", "eval-r2-luminance-light.png", "eval-s1-luminance-light.png", CGRect(x: 312, y: 126, width: 656, height: 140)),
        ("TRAIN · Color Vivid Bars & Circles (8-slot)", "TRAIN", "srgb-native-color-text-light.png", "eval-r2-color-text-light.png", "eval-s1-color-text-light.png", CGRect(x: 312, y: 126, width: 656, height: 140)),
        ("HELD-OUT VAL · Unseen 5-slot Checker + 60°/15° Oblique", "VAL", "srgb-native-validation-light.png", "eval-r2-validation-light.png", "eval-s1-validation-light.png", CGRect(x: 420, y: 126, width: 440, height: 140)),
        ("HELD-OUT VAL · Unseen 5-slot 10/14/20pt Text + 3-Split", "VAL", "srgb-native-validation-light.png", "eval-r2-validation-light.png", "eval-s1-validation-light.png", CGRect(x: 420, y: 556, width: 440, height: 140)),
        ("REAL WALLPAPER · Forest Dark Production Wide 8-slot (596×92pt)", "REAL", "srgb-native-prod-wide-forest-dark.png", "eval-r2-prod-wide-forest-dark.png", "eval-s1-prod-wide-forest-dark.png", CGRect(x: 318, y: 394, width: 644, height: 140)),
        ("REAL WALLPAPER · Coast Light Production Wide 8-slot (596×92pt)", "REAL", "srgb-native-prod-wide-coast-light.png", "eval-r2-prod-wide-coast-light.png", "eval-s1-prod-wide-coast-light.png", CGRect(x: 318, y: 394, width: 644, height: 140)),
    ]

    let margin: CGFloat = 44
    let colGap: CGFloat = 34
    let colW: CGFloat = 900
    let rowImgH: CGFloat = 192
    let rowStride: CGFloat = 248
    let headerH: CGFloat = 172
    let totalW = Int(margin * 2 + colW * 2 + colGap)
    let totalH = Int(headerH + CGFloat(pairs.count) * rowStride + 40)
    let ctx = makeCtx(totalW, totalH)

    ctx.setFillColor(CGColor(srgbRed: 0.07, green: 0.08, blue: 0.10, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: totalW, height: totalH))

    drawText(ctx, "Per-Pixel sRGB Error Heatmaps: Cal-R2 (Previous) vs S1 (Production Simplified Cal-R3, 2pt pad)", x: margin, yTop: 24, canvasH: totalH, size: 26, bold: true)
    drawText(ctx, "Notice the bright 1px rim outline on Cal-R2 (left) collapsing into near-zero dark navy on S1 (right) across charts, held-out val, and production wide wallpapers.", x: margin, yTop: 64, canvasH: totalH, size: 16, color: NSColor(white: 0.74, alpha: 1))

    let barX = margin, barYTop: CGFloat = 100, barW: CGFloat = 420, barH: CGFloat = 18
    for i in 0..<Int(barW) {
        let (r, g, b) = heatColor(Double(i) / Double(barW) * 65.0, maxVal: 65.0)
        ctx.setFillColor(CGColor(srgbRed: CGFloat(r)/255, green: CGFloat(g)/255, blue: CGFloat(b)/255, alpha: 1))
        ctx.fill(CGRect(x: barX + CGFloat(i), y: CGFloat(totalH) - barYTop - barH, width: 1.5, height: barH))
    }
    for v in [0, 15, 30, 45, 65] {
        drawText(ctx, v == 65 ? "65+" : "\(v)", x: barX + CGFloat(v) / 65.0 * barW - 8, yTop: barYTop + 22, canvasH: totalH, size: 14, color: NSColor(white: 0.8, alpha: 1))
    }
    drawText(ctx, "Left: |Cal-R2 (Prev Baseline) − Native .clear|", x: margin, yTop: 144, canvasH: totalH, size: 19, bold: true, color: NSColor(srgbRed: 1.0, green: 0.72, blue: 0.32, alpha: 1))
    drawText(ctx, "Right: |S1 (Prod Simplified Cal-R3, 2pt pad) − Native .clear|", x: margin + colW + colGap, yTop: 144, canvasH: totalH, size: 19, bold: true, color: NSColor(srgbRed: 0.32, green: 0.88, blue: 0.58, alpha: 1))

    var cache: [String: RGBImage] = [:]
    func getRGB(_ name: String) -> RGBImage {
        if let hit = cache[name] { return hit }
        let (_, img) = loadImage("\(dir)/\(name)")
        cache[name] = img
        return img
    }

    for (idx, p) in pairs.enumerated() {
        let yTop = headerH + CGFloat(idx) * rowStride
        let cropPx = CGRect(x: p.cropPt.origin.x * 2, y: p.cropPt.origin.y * 2, width: p.cropPt.width * 2, height: p.cropPt.height * 2)
        let nat = getRGB(p.nat), r2 = getRGB(p.r2), s1 = getRGB(p.s1)
        let (hm2, mae2) = makeHeatmapCG(a: r2, b: nat, cropTopPx: cropPx)
        let (hmS1, maeS1) = makeHeatmapCG(a: s1, b: nat, cropTopPx: cropPx)
        let deltaPct = (maeS1 / max(mae2, 1e-6) - 1.0) * 100.0
        let signStr = deltaPct <= 0 ? String(format: "−%.1f%%", abs(deltaPct)) : String(format: "+%.1f%%", deltaPct)

        let badgeColor: NSColor = p.tag == "REAL" ? NSColor(srgbRed: 0.38, green: 0.90, blue: 0.65, alpha: 1) : (p.tag == "VAL" ? NSColor(srgbRed: 0.98, green: 0.78, blue: 0.28, alpha: 1) : NSColor(srgbRed: 0.52, green: 0.80, blue: 1.0, alpha: 1))
        drawText(ctx, p.title, x: margin, yTop: yTop, canvasH: totalH, size: 18, bold: true, color: badgeColor)
        let statStr = String(format: "Strip MAE: Cal-R2 = %.2f  →  S1 = %.2f / 255  (%@)", mae2, maeS1, signStr)
        drawText(ctx, statStr, x: margin + colW + colGap, yTop: yTop, canvasH: totalH, size: 17, bold: true, color: .white)

        let drawW = min(colW, rowImgH * (p.cropPt.width / p.cropPt.height))
        let imgY = yTop + 30
        ctx.draw(hm2, in: CGRect(x: margin, y: CGFloat(totalH) - imgY - rowImgH, width: drawW, height: rowImgH))
        ctx.draw(hmS1, in: CGRect(x: margin + colW + colGap, y: CGFloat(totalH) - imgY - rowImgH, width: drawW, height: rowImgH))
    }

    let out = "\(dir)/s1-error-heatmaps.png"
    savePNG(ctx.makeImage()!, to: out)
    print("[VIS] Saved \(out)")
}

struct PlotSeries {
    let pts: [(Double, Double)]
    let color: CGColor
    let dashed: Bool
    let width: CGFloat
}

func drawPlot(
    _ ctx: CGContext, rectTop: CGRect, canvasH: Int,
    title: String, subtitle: String, xLabel: String, yLabel: String,
    xMin: Double, xMax: Double, yMin: Double, yMax: Double,
    xTicks: [Double], yTicks: [Double], series: [PlotSeries]
) {
    let cardCG = CGRect(x: rectTop.origin.x, y: CGFloat(canvasH) - rectTop.origin.y - rectTop.height, width: rectTop.width, height: rectTop.height)
    ctx.setFillColor(CGColor(srgbRed: 0.11, green: 0.125, blue: 0.15, alpha: 1))
    ctx.fill(cardCG)
    ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.12))
    ctx.setLineWidth(1.5)
    ctx.stroke(cardCG)

    drawText(ctx, title, x: rectTop.origin.x + 22, yTop: rectTop.origin.y + 16, canvasH: canvasH, size: 20, bold: true)
    drawText(ctx, subtitle, x: rectTop.origin.x + 22, yTop: rectTop.origin.y + 44, canvasH: canvasH, size: 14, color: NSColor(white: 0.72, alpha: 1))

    let padL: CGFloat = 68, padR: CGFloat = 26, padT: CGFloat = 82, padB: CGFloat = 54
    let plotW = rectTop.width - padL - padR
    let plotH = rectTop.height - padT - padB
    let px0 = rectTop.origin.x + padL
    let pyBotCG = CGFloat(canvasH) - (rectTop.origin.y + padT + plotH)

    func mapX(_ x: Double) -> CGFloat { px0 + CGFloat((x - xMin) / max(xMax - xMin, 1e-9)) * plotW }
    func mapY(_ y: Double) -> CGFloat { pyBotCG + CGFloat((y - yMin) / max(yMax - yMin, 1e-9)) * plotH }

    ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.10))
    ctx.setLineWidth(1)
    for xt in xTicks {
        let gx = mapX(xt)
        ctx.move(to: CGPoint(x: gx, y: pyBotCG)); ctx.addLine(to: CGPoint(x: gx, y: pyBotCG + plotH)); ctx.strokePath()
        let lbl = abs(xt - round(xt)) < 1e-3 ? "\(Int(round(xt)))" : String(format: "%.1f", xt)
        drawText(ctx, lbl, x: gx - 12, yTop: rectTop.origin.y + padT + plotH + 8, canvasH: canvasH, size: 13, color: NSColor(white: 0.65, alpha: 1))
    }
    for yt in yTicks {
        let gy = mapY(yt)
        ctx.move(to: CGPoint(x: px0, y: gy)); ctx.addLine(to: CGPoint(x: px0 + plotW, y: gy)); ctx.strokePath()
        let lbl = abs(yt - round(yt)) < 1e-3 ? "\(Int(round(yt)))" : String(format: "%.1f", yt)
        drawText(ctx, lbl, x: rectTop.origin.x + 14, yTop: CGFloat(canvasH) - gy - 9, canvasH: canvasH, size: 13, color: NSColor(white: 0.65, alpha: 1))
    }

    drawText(ctx, xLabel, x: px0 + plotW * 0.5 - 75, yTop: rectTop.origin.y + rectTop.height - 26, canvasH: canvasH, size: 14, color: NSColor(white: 0.78, alpha: 1))
    drawText(ctx, yLabel, x: rectTop.origin.x + 12, yTop: rectTop.origin.y + padT - 20, canvasH: canvasH, size: 13, color: NSColor(white: 0.78, alpha: 1))

    ctx.saveGState()
    ctx.clip(to: CGRect(x: px0, y: pyBotCG, width: plotW, height: plotH))
    for s in series {
        guard s.pts.count >= 2 else { continue }
        ctx.setStrokeColor(s.color)
        ctx.setLineWidth(s.width)
        ctx.setLineDash(phase: 0, lengths: s.dashed ? [9, 6] : [])
        ctx.beginPath()
        for (i, pt) in s.pts.enumerated() {
            let p = CGPoint(x: mapX(pt.0), y: mapY(pt.1))
            if i == 0 { ctx.move(to: p) } else { ctx.addLine(to: p) }
        }
        ctx.strokePath()
    }
    ctx.restoreGState()
    ctx.setLineDash(phase: 0, lengths: [])
}

func measureTransition10to90(_ profile: [(Double, Double)]) -> Double {
    guard let first = profile.first?.1, let last = profile.last?.1 else { return 0 }
    let lo = min(first, last), hi = max(first, last), span = hi - lo
    if span < 5 { return 0 }
    let t10 = lo + 0.1 * span, t90 = lo + 0.9 * span
    var x10: Double? = nil, x90: Double? = nil
    for i in 0..<(profile.count - 1) {
        let (x0, y0) = profile[i], (x1, y1) = profile[i + 1]
        if x10 == nil && ((y0 - t10) * (y1 - t10) <= 0) { x10 = x0 + (abs(y1 - y0) > 1e-6 ? (t10 - y0) / (y1 - y0) : 0) * (x1 - x0) }
        if x90 == nil && ((y0 - t90) * (y1 - t90) <= 0) { x90 = x0 + (abs(y1 - y0) > 1e-6 ? (t90 - y0) / (y1 - y0) : 0) * (x1 - x0) }
    }
    if let a = x10, let b = x90 { return abs(b - a) }
    return 0
}

func findEdgeX(_ img: RGBImage, yPt: Double, xStartPt: Double, xEndPt: Double) -> Double {
    let yPx = Int(round(yPt * 2))
    let lo = img.lum(Int(round(xStartPt * 2)), yPx), hi = img.lum(Int(round(xEndPt * 2)), yPx)
    let mid = 0.5 * (lo + hi)
    for x in Int(round(xStartPt * 2))..<Int(round(xEndPt * 2)) {
        let v0 = img.lum(x, yPx), v1 = img.lum(x + 1, yPx)
        if (v0 - mid) * (v1 - mid) <= 0 {
            return (Double(x) + (abs(v1 - v0) > 1e-6 ? (mid - v0) / (v1 - v0) : 0)) / 2.0
        }
    }
    return 0.5 * (xStartPt + xEndPt)
}

func buildOpticalCurvesS1(dir: String) {
    let (_, rawLum) = loadImage("\(dir)/chart-luminance.png")
    let (_, natLum) = loadImage("\(dir)/srgb-native-luminance-light.png")
    let (_, r2Lum)  = loadImage("\(dir)/eval-r2-luminance-light.png")
    let (_, r3Lum)  = loadImage("\(dir)/eval-s1-luminance-light.png")
    let (_, v4Lum)  = loadImage("\(dir)/eval-v4-luminance-light.png")

    let (_, natFD) = loadImage("\(dir)/srgb-native-real-forest-dark.png")
    let (_, r2FD)  = loadImage("\(dir)/eval-r2-real-forest-dark.png")
    let (_, r3FD)  = loadImage("\(dir)/eval-s1-real-forest-dark.png")

    let colNative = CGColor(srgbRed: 0.16, green: 0.62, blue: 1.0, alpha: 1)
    let colR2     = CGColor(srgbRed: 1.0, green: 0.70, blue: 0.24, alpha: 1)
    let colR3     = CGColor(srgbRed: 0.15, green: 0.88, blue: 0.52, alpha: 1)
    let colV4     = CGColor(srgbRed: 0.96, green: 0.34, blue: 0.38, alpha: 0.85)
    let colRaw    = CGColor(srgbRed: 0.55, green: 0.58, blue: 0.64, alpha: 0.55)

    // Panel 1: Forest Dark 8-slot Top Edge physical pixel profile (px -2 .. +8, exact user benchmark!)
    var fdNat: [(Double, Double)] = [], fdR2: [(Double, Double)] = [], fdR3: [(Double, Double)] = []
    for k in -2...8 {
        let py = 418 * 2 + k
        var sN = 0.0, s2 = 0.0, s3 = 0.0, n = 0
        for px in (540 * 2)..<(740 * 2) {
            sN += natFD.lum(px, py); s2 += r2FD.lum(px, py); s3 += r3FD.lum(px, py); n += 1
        }
        let xIdx = Double(k + 1) // 1 = 1st physical pixel inside top edge!
        fdNat.append((xIdx, sN / Double(n)))
        fdR2.append((xIdx, s2 / Double(n)))
        fdR3.append((xIdx, s3 / Double(n)))
    }

    // Panel 2: Core Blur #FFF/#000
    let b1Nat = (-20...20).map { (Double($0)/2, natLum.lum(580*2, 406*2 + $0)) }
    let b1R2  = (-20...20).map { (Double($0)/2, r2Lum.lum(580*2, 406*2 + $0)) }
    let b1R3  = (-20...20).map { (Double($0)/2, r3Lum.lum(580*2, 406*2 + $0)) }
    let w1N = measureTransition10to90(b1Nat), w12 = measureTransition10to90(b1R2), w13 = measureTransition10to90(b1R3)

    // Panel 3: Linear-Light Blur #808080/#000
    let grayRaw = Int(round(findEdgeX(rawLum, yPt: 196, xStartPt: 730, xEndPt: 752) * 2))
    let b2Nat = (-20...20).map { (Double($0)/2, natLum.lum(grayRaw + $0, 196*2)) }
    let b2R2  = (-20...20).map { (Double($0)/2, r2Lum.lum(grayRaw + $0, 196*2)) }
    let b2R3  = (-20...20).map { (Double($0)/2, r3Lum.lum(grayRaw + $0, 196*2)) }
    let w2N = measureTransition10to90(b2Nat), w22 = measureTransition10to90(b2R2), w23 = measureTransition10to90(b2R3)

    // Panel 4: Tone Transfer Curve
    var samplePts: [(Int, Int)] = [(430*2, 196*2), (640*2, 196*2), (850*2, 196*2)]
    for xPt in stride(from: 772, through: 916, by: 2) { samplePts.append((xPt*2, 646*2)) }
    var rows = samplePts.map { (rawLum.lum($0.0, $0.1), natLum.lum($0.0, $0.1), r2Lum.lum($0.0, $0.1), r3Lum.lum($0.0, $0.1)) }
    rows.sort { $0.0 < $1.0 }
    let toneId  = rows.map { ($0.0, $0.0) }
    let toneNat = rows.map { ($0.0, $0.1) }
    let toneR2  = rows.map { ($0.0, $0.2) }
    let toneR3  = rows.map { ($0.0, $0.3) }
    let toneErr2 = rows.map { abs($0.2 - $0.1) }.reduce(0, +) / Double(rows.count)
    let toneErr3 = rows.map { abs($0.3 - $0.1) }.reduce(0, +) / Double(rows.count)

    // Panel 5: Top-Edge Rim Profile on #000000 & #808080 (physical pixels -4..+20)
    var rimBlkNat: [(Double, Double)] = [], rimBlkR2: [(Double, Double)] = [], rimBlkR3: [(Double, Double)] = []
    var rimGryNat: [(Double, Double)] = [], rimGryR2: [(Double, Double)] = [], rimGryR3: [(Double, Double)] = []
    for k in -6...24 {
        let dIn = Double(k) * 0.5 + 0.25
        let py = 150 * 2 + k
        rimBlkNat.append((dIn, natLum.lum(860*2, py)))
        rimBlkR2.append((dIn,  r2Lum.lum(860*2, py)))
        rimBlkR3.append((dIn,  r3Lum.lum(860*2, py)))
        rimGryNat.append((dIn, natLum.lum(640*2, py)))
        rimGryR2.append((dIn,  r2Lum.lum(640*2, py)))
        rimGryR3.append((dIn,  r3Lum.lum(640*2, py)))
    }

    // Panel 6: Horizontal Distortion vs Depth (x=384pt)
    let refEdgeRaw = findEdgeX(rawLum, yPt: 626, xStartPt: 374, xEndPt: 394)
    var refNat: [(Double, Double)] = [], refV4: [(Double, Double)] = [], refR2: [(Double, Double)] = [], refR3: [(Double, Double)] = []
    for dIn in [2.0, 4, 6, 8, 10, 12, 14, 16, 18, 20, 24, 30, 38, 46] {
        let yPt = 580.0 + dIn
        refNat.append((dIn, findEdgeX(natLum, yPt: yPt, xStartPt: 372, xEndPt: 396) - refEdgeRaw))
        refV4.append((dIn,  findEdgeX(v4Lum,  yPt: yPt, xStartPt: 372, xEndPt: 396) - refEdgeRaw))
        refR2.append((dIn,  findEdgeX(r2Lum,  yPt: yPt, xStartPt: 372, xEndPt: 396) - refEdgeRaw))
        refR3.append((dIn,  findEdgeX(r3Lum,  yPt: yPt, xStartPt: 372, xEndPt: 396) - refEdgeRaw))
    }

    let W = 2400, H = 1480
    let ctx = makeCtx(W, H)
    ctx.setFillColor(CGColor(srgbRed: 0.07, green: 0.08, blue: 0.10, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))

    drawText(ctx, "Quantitative Optical Curves: macOS 27 Native .clear vs Cal-R2 vs S1 (Prod Simplified Cal-R3)", x: 44, yTop: 22, canvasH: H, size: 28, bold: true)

    let legItems: [(String, CGColor, Bool)] = [
        ("macOS 27 Native .clear (Ground Truth)", colNative, false),
        ("S1 (Prod Simplified Cal-R3: 25-tap, 2pt pad)", colR3, false),
        ("Cal-R2 (Previous Auto-Calibrated)", colR2, true),
        ("v4 Baseline (Ref)", colV4, true),
    ]
    var lx: CGFloat = 44
    for (lbl, col, dash) in legItems {
        ctx.setStrokeColor(col); ctx.setLineWidth(4); ctx.setLineDash(phase: 0, lengths: dash ? [8, 5] : [])
        ctx.move(to: CGPoint(x: lx, y: CGFloat(H) - 76)); ctx.addLine(to: CGPoint(x: lx + 34, y: CGFloat(H) - 76)); ctx.strokePath()
        ctx.setLineDash(phase: 0, lengths: [])
        drawText(ctx, lbl, x: lx + 42, yTop: 65, canvasH: H, size: 17, bold: true, color: NSColor(white: 0.90, alpha: 1))
        lx += CGFloat(lbl.count * 10 + 95)
    }

    let cw: CGFloat = 752, ch: CGFloat = 620, gap: CGFloat = 28
    let xCols: [CGFloat] = [44, 44 + cw + gap, 44 + (cw + gap) * 2]
    let yRows: [CGFloat] = [110, 110 + ch + gap]

    let fdPeakN = fdNat.filter { $0.0 >= 1 }.max(by: { $0.1 < $1.1 })!
    let fdPeak2 = fdR2.filter { $0.0 >= 1 }.max(by: { $0.1 < $1.1 })!
    let fdPeak3 = fdR3.filter { $0.0 >= 1 }.max(by: { $0.1 < $1.1 })!
    let fdPx1N = fdNat.first(where: { Int($0.0) == 1 })!.1
    let fdPx12 = fdR2.first(where: { Int($0.0) == 1 })!.1
    let fdPx13 = fdR3.first(where: { Int($0.0) == 1 })!.1

    drawPlot(ctx, rectTop: CGRect(x: xCols[0], y: yRows[0], width: cw, height: ch), canvasH: H,
             title: "1 · Forest Dark Top Edge (Physical Pixel 1..9)",
             subtitle: String(format: "px1 lum: Native=%.1f (peak@px%d) | Cal-R2=%.1f (peak@px%d) | S1=%.1f (peak@px%d)",
                              fdPx1N, Int(fdPeakN.0), fdPx12, Int(fdPeak2.0), fdPx13, Int(fdPeak3.0)),
             xLabel: "Physical 2× Pixel From Top Edge (1 = 1st inside)", yLabel: "Lum (0–255)",
             xMin: -1, xMax: 9, yMin: 40, yMax: 230,
             xTicks: [-1, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9], yTicks: [50, 90, 130, 170, 210],
             series: [
                PlotSeries(pts: [(1, 40), (1, 230)], color: colRaw, dashed: true, width: 1.5),
                PlotSeries(pts: fdR2, color: colR2, dashed: true, width: 3.2),
                PlotSeries(pts: fdNat, color: colNative, dashed: false, width: 4.5),
                PlotSeries(pts: fdR3, color: colR3, dashed: false, width: 3.5),
             ])

    drawPlot(ctx, rectTop: CGRect(x: xCols[1], y: yRows[0], width: cw, height: ch), canvasH: H,
             title: "2 · Core Blur Profile (#FFF / #000 Split)",
             subtitle: String(format: "10%%–90%% width: Native=%.2fpt | Cal-R2=%.2fpt | S1=%.2fpt", w1N, w12, w13),
             xLabel: "Distance Across B/W Split (pt)", yLabel: "Lum (0–255)",
             xMin: -8, xMax: 8, yMin: 20, yMax: 260,
             xTicks: [-8, -4, -2, 0, 2, 4, 8], yTicks: [40, 100, 160, 220, 255],
             series: [
                PlotSeries(pts: b1R2, color: colR2, dashed: true, width: 3.0),
                PlotSeries(pts: b1Nat, color: colNative, dashed: false, width: 4.5),
                PlotSeries(pts: b1R3, color: colR3, dashed: false, width: 3.4),
             ])

    drawPlot(ctx, rectTop: CGRect(x: xCols[2], y: yRows[0], width: cw, height: ch), canvasH: H,
             title: "3 · Linear-Light Blur (#808080 / #000)",
             subtitle: String(format: "10%%–90%% width: Native=%.2fpt | Cal-R2=%.2fpt | S1=%.2fpt", w2N, w22, w23),
             xLabel: "Distance Across Gray/Black Split (pt)", yLabel: "Lum (0–255)",
             xMin: -8, xMax: 8, yMin: 20, yMax: 170,
             xTicks: [-8, -4, -2, 0, 2, 4, 8], yTicks: [35, 70, 105, 140, 160],
             series: [
                PlotSeries(pts: b2R2, color: colR2, dashed: true, width: 3.0),
                PlotSeries(pts: b2Nat, color: colNative, dashed: false, width: 4.5),
                PlotSeries(pts: b2R3, color: colR3, dashed: false, width: 3.4),
             ])

    drawPlot(ctx, rectTop: CGRect(x: xCols[0], y: yRows[1], width: cw, height: ch), canvasH: H,
             title: "4 · Tone Transfer Curve (Raw → Glass)",
             subtitle: String(format: "MAE vs Native: Cal-R2=%.2f | S1=%.2f / 255", toneErr2, toneErr3),
             xLabel: "Raw Input Luminance (0–255)", yLabel: "Output (0–255)",
             xMin: 0, xMax: 255, yMin: 0, yMax: 260,
             xTicks: [0, 50, 100, 150, 200, 255], yTicks: [0, 50, 100, 150, 200, 255],
             series: [
                PlotSeries(pts: toneId, color: colRaw, dashed: true, width: 1.5),
                PlotSeries(pts: toneR2, color: colR2, dashed: true, width: 2.8),
                PlotSeries(pts: toneNat, color: colNative, dashed: false, width: 4.5),
                PlotSeries(pts: toneR3, color: colR3, dashed: false, width: 3.2),
             ])

    let rimGryPx1N = rimGryNat.first(where: { abs($0.0 - 0.25) < 0.05 })?.1 ?? 0
    let rimGryPx13 = rimGryR3.first(where: { abs($0.0 - 0.25) < 0.05 })?.1 ?? 0
    let rimBlkPx1N = rimBlkNat.first(where: { abs($0.0 - 0.25) < 0.05 })?.1 ?? 0
    let rimBlkPx13 = rimBlkR3.first(where: { abs($0.0 - 0.25) < 0.05 })?.1 ?? 0

    drawPlot(ctx, rectTop: CGRect(x: xCols[1], y: yRows[1], width: cw, height: ch), canvasH: H,
             title: "5 · Top-Edge Rim Profile (#000 & #808080)",
             subtitle: String(format: "px1 (0.25pt): #808 Native=%.0f vs S1=%.0f | #000 Native=%.0f vs S1=%.0f",
                              rimGryPx1N, rimGryPx13, rimBlkPx1N, rimBlkPx13),
             xLabel: "Distance From Top Edge (pt, 0.25 = 1st px)", yLabel: "Lum (0–255)",
             xMin: -3, xMax: 12, yMin: 0, yMax: 260,
             xTicks: [-2, 0, 1, 2, 4, 6, 8, 10, 12], yTicks: [0, 50, 100, 150, 200, 255],
             series: [
                PlotSeries(pts: [(0, 0), (0, 260)], color: colRaw, dashed: true, width: 1.5),
                PlotSeries(pts: rimBlkR2, color: colR2, dashed: true, width: 2.8),
                PlotSeries(pts: rimBlkNat, color: colNative, dashed: false, width: 4.2),
                PlotSeries(pts: rimBlkR3, color: colR3, dashed: false, width: 3.2),
                PlotSeries(pts: rimGryR2, color: colR2, dashed: true, width: 2.8),
                PlotSeries(pts: rimGryNat, color: colNative, dashed: false, width: 4.2),
                PlotSeries(pts: rimGryR3, color: colR3, dashed: false, width: 3.2),
             ])

    let cNat = refNat.last?.1 ?? 0, cR2 = refR2.last?.1 ?? 0, cR3 = refR3.last?.1 ?? 0, cV4 = refV4.last?.1 ?? 0
    drawPlot(ctx, rectTop: CGRect(x: xCols[2], y: yRows[1], width: cw, height: ch), canvasH: H,
             title: "6 · Horizontal Distortion vs Depth (x = 384pt)",
             subtitle: String(format: "Center shift (d=46pt): Native=%+.2fpt | R2=%+.2fpt | S1=%+.2fpt | v4=%+.2fpt",
                              cNat, cR2, cR3, cV4),
             xLabel: "Distance From Top Pill Edge (pt)", yLabel: "ΔX Shift (pt)",
             xMin: 0, xMax: 46, yMin: -4.5, yMax: 1.5,
             xTicks: [0, 8, 16, 24, 32, 40, 46], yTicks: [-4, -3, -2, -1, 0, 1],
             series: [
                PlotSeries(pts: [(0, 0), (46, 0)], color: colRaw, dashed: true, width: 1.5),
                PlotSeries(pts: refV4, color: colV4, dashed: true, width: 2.8),
                PlotSeries(pts: refR2, color: colR2, dashed: true, width: 2.8),
                PlotSeries(pts: refNat, color: colNative, dashed: false, width: 4.5),
                PlotSeries(pts: refR3, color: colR3, dashed: false, width: 3.2),
             ])

    let out = "\(dir)/s1-optical-curves.png"
    savePNG(ctx.makeImage()!, to: out)
    print("[VIS] Saved \(out)")
}

func buildSubpixelSheet(dir: String) {
    let (rawStrip, _) = loadImage("\(dir)/eval-subpixel-sweep.png")
    // Read measured sub-pixel metrics directly from calibration-result.json (never hardcode!)
    var subpxSummary = "Measured from calibration-result.json: unavailable"
    if let data = try? Data(contentsOf: URL(fileURLWithPath: "\(dir)/calibration-result.json")),
       let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       let sub = root["subpixel"] as? [String: Any],
       let r2 = sub["calR2"] as? [String: Any],
       let r3h = sub["calR3Historical"] as? [String: Any],
       let s1 = sub["s1"] as? [String: Any],
       let rip2 = r2["energyRipplePct"] as? Double,
       let rip3h = r3h["energyRipplePct"] as? Double,
       let ripS1 = s1["energyRipplePct"] as? Double,
       let step2 = r2["maxStepEnergyDelta"] as? Double,
       let step3h = r3h["maxStepEnergyDelta"] as? Double,
       let stepS1 = s1["maxStepEnergyDelta"] as? Double {
        subpxSummary = String(
            format: "Measured on #808080 (0.1pt steps, fixed 2× grid): ripple Cal-R2=%.2f%% | Cal-R3(1A)=%.2f%% | S1(Prod)=%.2f%%  (max step Δ: %.2f / %.2f / %.2f)",
            rip2, rip3h, ripS1, step2, step3h, stepS1
        )
    }

    let W = 2500, H = 960
    let ctx = makeCtx(W, H)
    ctx.setFillColor(CGColor(srgbRed: 0.08, green: 0.09, blue: 0.11, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))

    drawText(ctx, "Slow Sub-Pixel Motion Continuity Probe (0.0 → 1.0 pt Vertical Translation, Fixed Retina Grid)", x: 44, yTop: 22, canvasH: H, size: 28, bold: true)
    drawText(ctx, subpxSummary, x: 44, yTop: 62, canvasH: H, size: 16, color: NSColor(white: 0.75, alpha: 1))

    let steps = ["Δy = 0.0pt", "Δy = 0.2pt", "Δy = 0.4pt", "Δy = 0.6pt", "Δy = 0.8pt", "Δy = 1.0pt"]
    let srcTileW = rawStrip.width / 6, srcTileH = rawStrip.height / 3
    let tileW: CGFloat = 392
    let tileH: CGFloat = round(tileW * CGFloat(srcTileH) / CGFloat(srcTileW)) // exact 1:1 aspect ratio
    let gap: CGFloat = 12, x0: CGFloat = 44
    for (i, lbl) in steps.enumerated() {
        drawText(ctx, lbl, x: x0 + CGFloat(i) * (tileW + gap) + 140, yTop: 102, canvasH: H, size: 16, bold: true, color: NSColor(white: 0.88, alpha: 1))
    }

    let rowMeta: [(String, NSColor, CGFloat)] = [
        ("Row 1 · Cal-R2 (Previous Baseline, 28pt pad)", NSColor(srgbRed: 1.0, green: 0.72, blue: 0.32, alpha: 1), 132),
        ("Row 2 · Cal-R3 (Stage 1A Historical Baseline, 28pt pad, 4-tap FD normal)", NSColor(srgbRed: 0.52, green: 0.80, blue: 1.0, alpha: 1), 382),
        ("Row 3 · S1 (Production Simplified Cal-R3, 2pt pad, Analytical Normal + Integrated Rim)", NSColor(srgbRed: 0.32, green: 0.88, blue: 0.58, alpha: 1), 632),
    ]
    for (rIdx, (lbl, col, yLbl)) in rowMeta.enumerated() {
        drawText(ctx, lbl, x: x0, yTop: yLbl, canvasH: H, size: 18, bold: true, color: col)
        for i in 0..<6 {
            let crop = CGRect(x: i * srcTileW, y: rIdx * srcTileH, width: srcTileW, height: srcTileH)
            drawCropped(ctx, rawStrip, cropTopPx: crop, dstTopPx: CGRect(x: x0 + CGFloat(i) * (tileW + gap), y: yLbl + 30, width: tileW, height: tileH), canvasH: H)
        }
    }

    let out = "\(dir)/s1-subpixel-continuity.png"
    savePNG(ctx.makeImage()!, to: out)
    print("[VIS] Saved \(out)")
}

func buildProdGeometrySheet(dir: String) {
    let colLabels = [
        ("1 · macOS 27 Native .clear (Exact Prod Sizes)", NSColor(srgbRed: 0.35, green: 0.72, blue: 1.0, alpha: 1)),
        ("2 · Cal-R2 (Previous Baseline)", NSColor(srgbRed: 1.0, green: 0.72, blue: 0.32, alpha: 1)),
        ("3 · S1 (Production Simplified Cal-R3, 2pt pad)", NSColor(srgbRed: 0.32, green: 0.88, blue: 0.58, alpha: 1)),
    ]
    let wideRows: [(String, CGRect)] = [
        ("Production Wide 8-slot (596×92pt, r=28pt) — Bare Glass", CGRect(x: 318, y: 394, width: 644, height: 140)),
        ("Production Wide 3-slot (236×92pt, r=28pt) — Bare Glass", CGRect(x: 452, y: 544, width: 376, height: 140)),
        ("Production Wide 1-slot (92×92pt) + 3-slot Icons (236×92pt, 16pt inset)", CGRect(x: 224, y: 664, width: 556, height: 136)),
    ]
    for (wp, label) in [
        ("prod-wide-forest-dark", "Production Wide Geometry (92 / 236 / 596 pt) · Forest Dark [Harness Comparison]"),
        ("prod-wide-coast-light", "Production Wide Geometry (92 / 236 / 596 pt) · Coast Light [Harness Comparison]"),
    ] {
        let (nat, _) = loadImage("\(dir)/srgb-native-\(wp).png")
        let (r2, _)  = loadImage("\(dir)/eval-r2-\(wp).png")
        let (s1, _)  = loadImage("\(dir)/eval-s1-\(wp).png")
        build3ColSheet(
            title: label,
            subtitle: "Exact widths & 16pt icon inset verified from Launchers.tsx getBoundingClientRect() in real WKWebView.",
            colLabels: colLabels, imgs: [nat, r2, s1], rows: wideRows,
            outPath: "\(dir)/s1-\(wp).png"
        )
    }

    let narrowRows: [(String, CGRect)] = [
        ("Production Narrow 4-slot (296×92pt, r=28pt) — Bare Glass", CGRect(x: 35, y: 394, width: 360, height: 140)),
        ("Production Narrow 3-slot (228×92pt, r=28pt) — Bare Glass", CGRect(x: 35, y: 544, width: 360, height: 140)),
        ("Production Narrow 1-slot (92×92pt, r=28pt) — Bare Glass", CGRect(x: 35, y: 664, width: 360, height: 136)),
    ]
    for (wp, label) in [
        ("prod-narrow-forest-dark", "Production Narrow Geometry (92 / 228 / 296 pt, 430pt Viewport) · Forest Dark"),
        ("prod-narrow-dusk-light",  "Production Narrow Geometry (92 / 228 / 296 pt, 430pt Viewport) · Dusk Light"),
    ] {
        let (nat, _) = loadImage("\(dir)/srgb-native-\(wp).png")
        let (r2, _)  = loadImage("\(dir)/eval-r2-\(wp).png")
        let (s1, _)  = loadImage("\(dir)/eval-s1-\(wp).png")
        build3ColSheet(
            title: label,
            subtitle: "Exact narrow-tier widths verified from Launchers.tsx getBoundingClientRect() at 430×800 viewport.",
            colLabels: colLabels, imgs: [nat, r2, s1], rows: narrowRows,
            outPath: "\(dir)/s1-\(wp).png"
        )
    }
}

func buildProdAppMontage(dir: String) {
    // 6 wide real production component captures (Launchers.tsx bundle in WKWebView) + 2 narrow captures + 2x aspect-true zooms!
    // Every panel enforces exact 1:1 natural pixel aspect ratio (zero stretching).
    let wideShots = [
        ("Forest Light (Wide 3-slot · 236×92pt)", "prodapp-wide-forest-light.png"),
        ("Forest Dark (Wide 3-slot · 236×92pt)",  "prodapp-wide-forest-dark.png"),
        ("Coast Light (Wide 3-slot · 236×92pt)",  "prodapp-wide-coast-light.png"),
        ("Coast Dark (Wide 3-slot · 236×92pt)",   "prodapp-wide-coast-dark.png"),
        ("Dusk Light (Wide 3-slot · 236×92pt)",   "prodapp-wide-dusk-light.png"),
        ("Dusk Dark (Wide 3-slot · 236×92pt)",    "prodapp-wide-dusk-dark.png"),
    ]
    let cardW: CGFloat = 752
    // Wide source is 2560x1600; crop bottom 1280px (exact 2:1 aspect) -> dst is exact 752x376!
    let cardH: CGFloat = 376
    let gap: CGFloat = 28
    let row3Y: CGFloat = 110 + 2 * (cardH + 56) + 12
    // Narrow source is 860x1600; crop bottom 700px (ratio 860/700) -> dst width 560, height = round(560*700/860) = 456!
    let narrowW: CGFloat = 560, narrowH: CGFloat = 456
    let W = 2400
    let H = Int(row3Y + 28 + narrowH + 44)
    let ctx = makeCtx(W, H)
    ctx.setFillColor(CGColor(srgbRed: 0.08, green: 0.09, blue: 0.11, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))

    drawText(ctx, "Real Production Component Captures (Launchers.tsx + dockLiquidGlass.ts in macOS 27 WKWebView)", x: 44, yTop: 22, canvasH: H, size: 28, bold: true)
    drawText(ctx, "Rendered directly by packaged production Astryx host bundle across all 6 wallpapers + narrow tier. All crops preserve exact 1:1 aspect ratio.", x: 44, yTop: 62, canvasH: H, size: 16, color: NSColor(white: 0.74, alpha: 1))

    for (idx, (lbl, file)) in wideShots.enumerated() {
        let col = idx % 3, row = idx / 3
        let x = 44 + CGFloat(col) * (cardW + gap)
        let y = 110 + CGFloat(row) * (cardH + 56)
        drawText(ctx, lbl, x: x, yTop: y, canvasH: H, size: 18, bold: true, color: NSColor(srgbRed: 0.32, green: 0.88, blue: 0.58, alpha: 1))
        let (cg, _) = loadImage("\(dir)/\(file)")
        let cropW = CGFloat(cg.width)
        let cropH = round(cropW * (cardH / cardW)) // exact 1:1 aspect ratio
        let cropY = max(0, CGFloat(cg.height) - cropH)
        drawCropped(ctx, cg, cropTopPx: CGRect(x: 0, y: cropY, width: cropW, height: cropH), dstTopPx: CGRect(x: x, y: y + 28, width: cardW, height: cardH), canvasH: H)
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.14))
        ctx.setLineWidth(1.5)
        ctx.stroke(CGRect(x: x, y: CGFloat(H) - (y + 28) - cardH, width: cardW, height: cardH))
    }

    let narrowItems = [
        ("Narrow Tier (430pt) · Forest Dark (228×92pt)", "prodapp-narrow-forest-dark.png"),
        ("Narrow Tier (430pt) · Dusk Light (228×92pt)",  "prodapp-narrow-dusk-light.png"),
    ]
    for (i, (lbl, file)) in narrowItems.enumerated() {
        let x = 44 + CGFloat(i) * (narrowW + gap)
        drawText(ctx, lbl, x: x, yTop: row3Y, canvasH: H, size: 18, bold: true, color: NSColor(srgbRed: 0.52, green: 0.80, blue: 1.0, alpha: 1))
        let (cg, _) = loadImage("\(dir)/\(file)")
        let cropW = CGFloat(cg.width)
        let cropH = round(cropW * (narrowH / narrowW)) // exact 1:1 aspect ratio
        let cropY = max(0, CGFloat(cg.height) - cropH)
        drawCropped(ctx, cg, cropTopPx: CGRect(x: 0, y: cropY, width: cropW, height: cropH), dstTopPx: CGRect(x: x, y: row3Y + 28, width: narrowW, height: narrowH), canvasH: H)
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.14))
        ctx.setLineWidth(1.5)
        ctx.stroke(CGRect(x: x, y: CGFloat(H) - (row3Y + 28) - narrowH, width: narrowW, height: narrowH))
    }

    // Right half of bottom row: exact 1:1 aspect-ratio magnified crop (1368x240 -> 1140x200, ratio 5.7000)
    let zoomItems = [
        ("Aspect-True Edge Zoom · Real Production Forest Dark Dock", "prodapp-wide-forest-dark.png"),
        ("Aspect-True Edge Zoom · Real Production Coast Light Dock", "prodapp-wide-coast-light.png"),
    ]
    for (i, (lbl, file)) in zoomItems.enumerated() {
        let x: CGFloat = 44 + 2 * (narrowW + gap)
        let y: CGFloat = row3Y + CGFloat(i) * 242
        let dstW: CGFloat = 1140, dstH: CGFloat = 200
        drawText(ctx, lbl, x: x, yTop: y, canvasH: H, size: 17, bold: true, color: NSColor(srgbRed: 0.98, green: 0.78, blue: 0.28, alpha: 1))
        let (cg, _) = loadImage("\(dir)/\(file)")
        let ch: CGFloat = 240
        let cw: CGFloat = round(ch * (dstW / dstH)) // exact 1368px -> 5.7000
        let cx = (CGFloat(cg.width) - cw) * 0.5
        let cy = max(0, CGFloat(cg.height) - ch - 28)
        drawCropped(ctx, cg, cropTopPx: CGRect(x: cx, y: cy, width: cw, height: ch), dstTopPx: CGRect(x: x, y: y + 26, width: dstW, height: dstH), canvasH: H)
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.14))
        ctx.setLineWidth(1.5)
        ctx.stroke(CGRect(x: x, y: CGFloat(H) - (y + 26) - dstH, width: dstW, height: dstH))
    }

    let out = "\(dir)/s1-prod-component-6wallpapers.png"
    savePNG(ctx.makeImage()!, to: out)
    print("[VIS] Saved \(out)")
}

let dir = CommandLine.arguments[1]
let colLabels = [
    ("1 · macOS 27 Native .clear (Ground Truth)", NSColor(srgbRed: 0.35, green: 0.72, blue: 1.0, alpha: 1)),
    ("2 · Cal-R2 (Previous Baseline)", NSColor(srgbRed: 1.0, green: 0.72, blue: 0.32, alpha: 1)),
    ("3 · S1 (Prod Simplified Cal-R3, 2pt pad)", NSColor(srgbRed: 0.32, green: 0.88, blue: 0.58, alpha: 1)),
]
let colLabelsHistorical = [
    ("1 · macOS 27 Native .clear (Ground Truth)", NSColor(srgbRed: 0.35, green: 0.72, blue: 1.0, alpha: 1)),
    ("2 · Cal-R3 (Stage 1A Historical, 28pt pad)", NSColor(srgbRed: 0.52, green: 0.80, blue: 1.0, alpha: 1)),
    ("3 · S1 (Prod Simplified Cal-R3, 2pt pad)", NSColor(srgbRed: 0.32, green: 0.88, blue: 0.58, alpha: 1)),
]
let gridRows: [(String, CGRect)] = [
    ("Band 1 · 8-slot Full Width (608×92pt)", CGRect(x: 312, y: 126, width: 656, height: 140)),
    ("Band 2 · 1-slot (100×92pt) + 3-slot (248×92pt)", CGRect(x: 216, y: 336, width: 572, height: 140)),
    ("Band 3 · 8-slot Full Width (608×92pt)", CGRect(x: 312, y: 556, width: 656, height: 140)),
]
let valRows: [(String, CGRect)] = [
    ("HELD-OUT Band 1 · Unseen 5-slot (392×92pt) — 14pt Navy/Cream Checker & 60°/15° Oblique", CGRect(x: 416, y: 126, width: 448, height: 140)),
    ("HELD-OUT Band 2 · Unseen 1-slot 45° B/W Split + Shifted 3-slot Unseen Hues", CGRect(x: 216, y: 336, width: 636, height: 140)),
    ("HELD-OUT Band 3 · Unseen 5-slot (392×92pt) — 10/14/20pt Text & 3-Split", CGRect(x: 416, y: 556, width: 448, height: 140)),
]
let realRows: [(String, CGRect)] = [
    ("Bare Glass · 8-slot (608×92pt)", CGRect(x: 312, y: 394, width: 656, height: 140)),
    ("Bare Glass · 3-slot (248×92pt)", CGRect(x: 440, y: 544, width: 400, height: 140)),
    ("Bare 1-slot (100×92pt) + 3-slot Icons (Harness Synthesis)", CGRect(x: 216, y: 664, width: 572, height: 136)),
]

for (name, title, rows) in [
    ("luminance", "Optical Chart · Luminance, Tone, Splits & 1px Rim (Native | Cal-R2 | S1)", gridRows),
    ("geometry", "Optical Chart · Checkerboards, Diagonals & Concentric Circles (Native | Cal-R2 | S1)", gridRows),
    ("color-text", "Optical Chart · Vivid Colors, Rainbow Gradients & Text (Native | Cal-R2 | S1)", gridRows),
    ("validation", "STRICTLY HELD-OUT Validation Chart (Native | Cal-R2 | S1)", valRows),
] {
    let (nat, _) = loadImage("\(dir)/srgb-native-\(name)-light.png")
    let (r2, _)  = loadImage("\(dir)/eval-r2-\(name)-light.png")
    let (s1, _)  = loadImage("\(dir)/eval-s1-\(name)-light.png")
    build3ColSheet(
        title: title,
        subtitle: "Identical 1280×800 @2x sRGB background, position, radius=28pt. Full 25-tap blur preserved.",
        colLabels: colLabels, imgs: [nat, r2, s1], rows: rows,
        outPath: "\(dir)/s1-compare-\(name).png"
    )
}

// Explicit 1A Historical Cal-R3 vs Production S1 side-by-side verification on held-out validation & forest-dark
do {
    let (natV, _) = loadImage("\(dir)/srgb-native-validation-light.png")
    let (r3V, _)  = loadImage("\(dir)/eval-calr3-1a-validation-light.png")
    let (s1V, _)  = loadImage("\(dir)/eval-s1-validation-light.png")
    build3ColSheet(
        title: "1A Historical Cal-R3 vs Production S1 · Held-Out Validation",
        subtitle: "Confirms Stage 1A Cal-R3 (28pt pad, 4-tap FD) remains reproducible alongside simplified S1 (2pt pad, analytical normal).",
        colLabels: colLabelsHistorical, imgs: [natV, r3V, s1V], rows: valRows,
        outPath: "\(dir)/s1-vs-calr3-1a-validation.png"
    )
}

for (wp, label) in [
    ("forest-light", "Real Wallpaper [Harness Comparison] · Forest Light (Native | Cal-R2 | S1)"),
    ("forest-dark",  "Real Wallpaper [Harness Comparison] · Forest Dark (Native | Cal-R2 | S1)"),
    ("coast-light",  "Real Wallpaper [Harness Comparison] · Coast Light (Native | Cal-R2 | S1)"),
    ("coast-dark",   "Real Wallpaper [Harness Comparison] · Coast Dark (Native | Cal-R2 | S1)"),
    ("dusk-light",   "Real Wallpaper [Harness Comparison] · Dusk Light (Native | Cal-R2 | S1)"),
    ("dusk-dark",    "Real Wallpaper [Harness Comparison] · Dusk Dark (Native | Cal-R2 | S1)"),
] {
    let (nat, _) = loadImage("\(dir)/srgb-native-real-\(wp).png")
    let (r2, _)  = loadImage("\(dir)/eval-r2-real-\(wp).png")
    let (s1, _)  = loadImage("\(dir)/eval-s1-real-\(wp).png")
    build3ColSheet(
        title: label,
        subtitle: "Strictly zero per-wallpaper tuning. Compare 1px top/bottom rim crispness and blur softness between Cal-R2 and S1.",
        colLabels: colLabels, imgs: [nat, r2, s1], rows: realRows,
        outPath: "\(dir)/s1-real-\(wp).png"
    )
}

buildHeatmapR2vsS1(dir: dir)
buildOpticalCurvesS1(dir: dir)
buildSubpixelSheet(dir: dir)
buildProdGeometrySheet(dir: dir)
if FileManager.default.fileExists(atPath: "\(dir)/prodapp-wide-forest-light.png") {
    buildProdAppMontage(dir: dir)
}
print("[VIS] ALL S1 & HISTORICAL CAL-R3 VISUAL DELIVERABLES GENERATED")
