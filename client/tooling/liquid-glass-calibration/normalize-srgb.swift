import CoreGraphics
import ImageIO
import Foundation

let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
func loadCG(_ path: String) -> CGImage {
    let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil)!
    return CGImageSourceCreateImageAtIndex(src, 0, nil)!
}
func toSRGBBytes(_ img: CGImage) -> [UInt8] {
    let w = img.width, h = img.height
    var buf = [UInt8](repeating: 0, count: w * h * 4)
    let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    return buf
}
func saveSRGB(_ img: CGImage, _ path: String) {
    let w = img.width, h = img.height
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    let out = ctx.makeImage()!
    let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, out, nil)
    CGImageDestinationFinalize(dest)
}

// Usage: normalize-srgb <in-png> <out-srgb-png> [raw-ref-png]
let inPath = CommandLine.arguments[1]
let outPath = CommandLine.arguments[2]
let srcImg = loadCG(inPath)
let srcProfile = srcImg.colorSpace?.name as String? ?? "unknown"
saveSRGB(srcImg, outPath)
if CommandLine.arguments.count >= 4 {
    let rawRef = loadCG(CommandLine.arguments[3])
    let normImg = loadCG(outPath)
    let a = toSRGBBytes(rawRef)
    let b = toSRGBBytes(normImg)
    // Sample uncovered raw background region (yTop=550..720 -> px 1100..1440, x=20..220 -> px 40..440)
    // Wait: avoid titlebar traffic lights & avoid all glass pills (x=20..180 pt, yTop=120..760 pt is ALWAYS uncovered!)
    var sumAbs = 0.0
    var count = 0
    for y in stride(from: 260, to: 1500, by: 4) {
        for x in stride(from: 40, to: 360, by: 4) {
            let idx = (y * 2560 + x) * 4
            sumAbs += abs(Double(a[idx]) - Double(b[idx]))
            sumAbs += abs(Double(a[idx+1]) - Double(b[idx+1]))
            sumAbs += abs(Double(a[idx+2]) - Double(b[idx+2]))
            count += 3
        }
    }
    let mae = sumAbs / Double(count)
    print(String(format: "NORMALIZED %@ (srcProfile=%@) -> sRGB | uncovered bg MAE = %.3f / 255", URL(fileURLWithPath: outPath).lastPathComponent, srcProfile, mae))
}
