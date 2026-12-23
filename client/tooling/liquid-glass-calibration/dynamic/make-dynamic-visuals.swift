import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Dynamically builds 1:1 aspect-true Dock 1B verification sheets from verify-dock-motion-result.json
// and captured real-WKWebView PNG snapshots (zero hardcoded metrics).
// Usage: make-dynamic-visuals <work_dir> <out_dir>
guard CommandLine.arguments.count >= 3 else {
    fputs("Usage: make-dynamic-visuals <work_dir> <out_dir>\n", stderr)
    exit(1)
}
let workDir = CommandLine.arguments[1]
let outDir = CommandLine.arguments[2]
try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

func loadPNG(_ path: String) -> CGImage? {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
        return nil
    }
    return img
}

func savePNG(_ img: CGImage, to path: String) {
    let url = URL(fileURLWithPath: path)
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        fatalError("Failed dest \(path)")
    }
    CGImageDestinationAddImage(dest, img, nil)
    CGImageDestinationFinalize(dest)
}

func makeCtx(w: Int, h: Int) -> CGContext {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.setFillColor(CGColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    return ctx
}

func drawText(_ ctx: CGContext, _ text: String, x: CGFloat, yTop: CGFloat, totalH: CGFloat,
              size: CGFloat, bold: Bool = false, color: NSColor = .white) {
    let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = nsCtx
    let font = bold ? NSFont.systemFont(ofSize: size, weight: .semibold)
                    : NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
    NSAttributedString(string: text, attributes: attrs)
        .draw(at: NSPoint(x: x, y: totalH - yTop - size * 1.25))
    NSGraphicsContext.restoreGraphicsState()
}

let verifyData = try Data(contentsOf: URL(fileURLWithPath: "\(workDir)/verify-dock-motion-result.json"))
let verifyJson = try JSONSerialization.jsonObject(with: verifyData) as! [String: Any]
let scenarios = verifyJson["scenarios"] as! [String: Any]

let tiles: [(String, String)] = [
    ("1 · 3 格静止基线（S1 固定外壳）", "\(workDir)/snaps/s1-idle-3slot.png"),
    ("2 · 末尾插入 2→3 (+66ms)", "\(workDir)/snaps/expand-last-66ms.png"),
    ("3 · 末尾插入 2→3 (+133ms)", "\(workDir)/snaps/expand-last-133ms.png"),
    ("4 · 末尾插入 2→3 (+200ms)", "\(workDir)/snaps/expand-last-200ms.png"),
    ("5 · 首位插入 2→3 (+150ms)", "\(workDir)/snaps/expand-first-150ms.png"),
    ("6 · 中间插入 2→3 (+150ms)", "\(workDir)/snaps/expand-middle-150ms.png"),
]

let loaded: [(String, CGImage)] = tiles.compactMap { (lbl, path) in
    guard let img = loadPNG(path) else { return nil }
    return (lbl, img)
}

if !loaded.isEmpty {
    let cropW = 860, cropH = 260
    let cols = 2
    let rows = (loaded.count + cols - 1) / cols
    let padX = 28, gapX = 24, gapY = 48, headerH = 112, footerH = 128
    let W = padX * 2 + cropW * cols + gapX * (cols - 1)
    let H = headerH + rows * (cropH + gapY) + footerH
    let ctx = makeCtx(w: W, h: H)
    let fH = CGFloat(H)

    drawText(ctx, "正式固定外壳 <Launchers /> + S1 扩宽显现关键帧（1:1 原始像素无拉伸）",
             x: 28, yTop: 18, totalH: fH, size: 22, bold: true)

    let expLast = scenarios["expand2to3Last"] as? [String: Any] ?? [:]
    let expFirst = scenarios["expand2to3First"] as? [String: Any] ?? [:]
    let expMid = scenarios["expand2to3Middle"] as? [String: Any] ?? [:]
    let g7 = scenarios["earlyReleaseRegrabEscapeRollback"] as? [String: Any] ?? [:]
    let esc = g7["activeEsc"] as? [String: Any] ?? [:]
    let osc = scenarios["rapidOscillation60ms"] as? [String: Any] ?? [:]

    func numVal(_ obj: [String: Any], _ key: String) -> Double {
        return (obj[key] as? NSNumber)?.doubleValue ?? -1
    }

    let sub = String(
        format: "DOM 按钮重叠(末/首/中): %.3f/%.3f/%.3fpt | 越界: %.3f/%.3f/%.3fpt | 60ms换位: t98=%.0fms 驱动=%d 同帧GL差=%.3fpt",
        numVal(expLast, "maxOverlapPt"),
        numVal(expFirst, "maxOverlapPt"),
        numVal(expMid, "maxOverlapPt"),
        numVal(expLast, "maxOverflowPt"),
        numVal(expFirst, "maxOverflowPt"),
        numVal(expMid, "maxOverflowPt"),
        numVal(osc, "t98FromOnsetMs"),
        Int(numVal(osc, "totalWidthDrivers")),
        numVal(osc, "maxSameFrameGlDiffPt")
    )
    drawText(ctx, sub, x: 28, yTop: 52, totalH: fH, size: 13.5, color: NSColor(red: 0.45, green: 0.92, blue: 0.65, alpha: 1))

    for (i, (lbl, img)) in loaded.enumerated() {
        let r = i / cols
        let c = i % cols
        let x = CGFloat(padX + c * (cropW + gapX))
        let yTop = CGFloat(headerH + r * (cropH + gapY))
        drawText(ctx, lbl, x: x, yTop: yTop - 24, totalH: fH, size: 14, bold: true, color: NSColor(white: 0.90, alpha: 1))
        let sx = max(0, (img.width - cropW) / 2)
        let sy = max(0, img.height - cropH - 12)
        if let subImg = img.cropping(to: CGRect(x: sx, y: sy, width: min(cropW, img.width), height: min(cropH, img.height))) {
            ctx.draw(subImg, in: CGRect(x: x, y: fH - yTop - CGFloat(cropH), width: CGFloat(cropW), height: CGFloat(cropH)))
            ctx.setStrokeColor(CGColor(red: 0.30, green: 0.34, blue: 0.42, alpha: 1))
            ctx.setLineWidth(1)
            ctx.stroke(CGRect(x: x, y: fH - yTop - CGFloat(cropH), width: CGFloat(cropW), height: CGFloat(cropH)))
        }
    }

    let escSummary = String(
        format: "Escape 取消(focus=%@): 取消前预览=%@ -> 取消后预览=%@ | 后续提交=%d | 复原宽=%.0fpt",
        (esc["activeTagBeforeEsc"] as? String) ?? "?",
        ((esc["previewBeforeEsc"] as? Bool) ?? false) ? "有" : "无",
        ((esc["previewAfterEsc"] as? Bool) ?? true) ? "残留" : "已清除",
        (esc["commandsCommitted"] as? Int) ?? -1,
        numVal(esc, "restoredDockWidthPt")
    )
    drawText(ctx, escSummary, x: 28, yTop: CGFloat(H - footerH + 22), totalH: fH, size: 14, color: NSColor(white: 0.86, alpha: 1))
    drawText(ctx, "所有指标由 verify-dock-motion-result.json 实时读取，无写死数值；截图保留 1:1 Retina 像素比例。",
             x: 28, yTop: CGFloat(H - footerH + 56), totalH: fH, size: 13, color: NSColor(white: 0.65, alpha: 1))

    let outPath = "\(outDir)/1b3-expand-overlap-audit.png"
    savePNG(ctx.makeImage()!, to: outPath)
    print("[DYN-VIS] Saved \(outPath)")
}
