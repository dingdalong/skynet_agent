import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

// Frame-by-frame sub-pixel tracker for macOS 27 System Dock active drag recordings.
// Usage: analyze-active-drag <recording_base_dir> [out_trace_json]
guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: analyze-active-drag <recording_base_dir> [out_trace_json]\n", stderr)
    exit(1)
}
let baseDir = CommandLine.arguments[1]
let outPath = CommandLine.arguments.count >= 3 ? CommandLine.arguments[2] : "\(baseDir)/active-drag-trace.json"
let recDir = "\(baseDir)/rec-active-drag"
let recPath = "\(recDir)/recording.mp4"
let sessionData = try Data(contentsOf: URL(fileURLWithPath: "\(recDir)/session.json"))
let sessionJson = try JSONSerialization.jsonObject(with: sessionData) as! [String: Any]
let startUnixMs = (sessionJson["started_at_unix_ms"] as! NSNumber).doubleValue

struct DragEv {
    let unixMs: Double
    let pad: String
    let type: String
    let x: Double
    let y: Double
}
var dragEvents: [DragEv] = []
let logText = try String(contentsOfFile: "\(baseDir)/drag-events.log", encoding: .utf8)
for raw in logText.split(separator: "\n") {
    let parts = raw.split(separator: " ")
    if parts.count >= 5,
       let ms = Double(parts[0]),
       let x = Double(parts[3]),
       let y = Double(parts[4]) {
        dragEvents.append(DragEv(unixMs: ms, pad: String(parts[1]), type: String(parts[2]), x: x, y: y))
    }
}

struct DragPass {
    let id: Int
    let pad: String
    let startMs: Double
    let endMs: Double
    let events: [DragEv]
}
var passes: [DragPass] = []
var cur: [DragEv] = []
for ev in dragEvents {
    if ev.type == "MOUSEDOWN" {
        if !cur.isEmpty {
            passes.append(DragPass(id: passes.count + 1, pad: cur[0].pad, startMs: cur.first!.unixMs, endMs: cur.last!.unixMs, events: cur))
            cur = []
        }
    }
    cur.append(ev)
    if ev.type == "END" {
        passes.append(DragPass(id: passes.count + 1, pad: cur[0].pad, startMs: cur.first!.unixMs, endMs: cur.last!.unixMs, events: cur))
        cur = []
    }
}
if !cur.isEmpty {
    passes.append(DragPass(id: passes.count + 1, pad: cur[0].pad, startMs: cur.first!.unixMs, endMs: cur.last!.unixMs, events: cur))
}
print("Parsed \(passes.count) drag passes from \(dragEvents.count) events")

func pointerAt(_ unixMs: Double) -> (passId: Int, x: Double, y: Double, active: Bool) {
    for p in passes {
        if unixMs >= p.startMs - 40 && unixMs <= p.endMs + 40 {
            let evs = p.events
            if unixMs <= evs.first!.unixMs { return (p.id, evs.first!.x, evs.first!.y, unixMs >= p.startMs) }
            if unixMs >= evs.last!.unixMs  { return (p.id, evs.last!.x,  evs.last!.y,  unixMs <= p.endMs) }
            for i in 0..<(evs.count - 1) {
                let a = evs[i], b = evs[i + 1]
                if unixMs >= a.unixMs && unixMs <= b.unixMs {
                    let dt = max(1e-6, b.unixMs - a.unixMs)
                    let f = (unixMs - a.unixMs) / dt
                    return (p.id, a.x + (b.x - a.x) * f, a.y + (b.y - a.y) * f, true)
                }
            }
        }
    }
    return (0, -1, -1, false)
}

let asset = AVURLAsset(url: URL(fileURLWithPath: recPath))
let sem = DispatchSemaphore(value: 0)
var videoTrack: AVAssetTrack?
Task {
    let tracks = try await asset.loadTracks(withMediaType: .video)
    videoTrack = tracks.first
    sem.signal()
}
sem.wait()
guard let track = videoTrack else { fatalError("No video track") }

let reader = try AVAssetReader(asset: asset)
let trackOut = AVAssetReaderTrackOutput(track: track, outputSettings: [
    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
])
reader.add(trackOut)
guard reader.startReading() else { fatalError("Reader failed") }

struct IconTemplate {
    let name: String
    let restCx: Int
    let halfW: Int
    let y0: Int
    let y1: Int
    let strideY: Int
    var rgb: [Float]
}

var templates: [IconTemplate] = []
var refFrameCaptured = false

func sampleRGB(_ base: UnsafePointer<UInt8>, _ bpr: Int, _ x: Int, _ y: Int) -> (Float, Float, Float) {
    let off = y * bpr + x * 4
    return (Float(base[off + 2]), Float(base[off + 1]), Float(base[off]))
}

func buildTemplate(name: String, restCx: Int, base: UnsafePointer<UInt8>, bpr: Int) -> IconTemplate {
    let halfW = 20, y0 = 908, y1 = 948, strideY = 4
    var rgb: [Float] = []
    for y in stride(from: y0, to: y1, by: strideY) {
        for dx in -halfW...halfW {
            let (r, g, b) = sampleRGB(base, bpr, restCx + dx, y)
            rgb.append(r); rgb.append(g); rgb.append(b)
        }
    }
    return IconTemplate(name: name, restCx: restCx, halfW: halfW, y0: y0, y1: y1, strideY: strideY, rgb: rgb)
}

func matchTemplate(_ tpl: IconTemplate, base: UnsafePointer<UInt8>, bpr: Int, width: Int, searchMin: Int, searchMax: Int) -> (cx: Double, mse: Double) {
    let lo = max(tpl.halfW + 1, searchMin)
    let hi = min(width - tpl.halfW - 2, searchMax)
    var bestX = tpl.restCx
    var bestErr = Double.greatestFiniteMagnitude
    var errs: [Double] = Array(repeating: 0, count: hi - lo + 1)
    let count = Double(tpl.rgb.count)
    for cx in lo...hi {
        var sumSq = 0.0
        var idx = 0
        for y in stride(from: tpl.y0, to: tpl.y1, by: tpl.strideY) {
            let rowPtr = base.advanced(by: y * bpr)
            for dx in -tpl.halfW...tpl.halfW {
                let off = (cx + dx) * 4
                let dr = Double(Float(rowPtr[off + 2]) - tpl.rgb[idx])
                let dg = Double(Float(rowPtr[off + 1]) - tpl.rgb[idx + 1])
                let db = Double(Float(rowPtr[off])     - tpl.rgb[idx + 2])
                sumSq += dr*dr + dg*dg + db*db
                idx += 3
            }
        }
        let mse = sumSq / count
        errs[cx - lo] = mse
        if mse < bestErr {
            bestErr = mse
            bestX = cx
        }
    }
    var subX = Double(bestX)
    let bi = bestX - lo
    if bi > 0 && bi < errs.count - 1 {
        let a = errs[bi - 1], b = errs[bi], c = errs[bi + 1]
        let denom = (a - 2*b + c)
        if denom > 1e-6 {
            let delta = 0.5 * (a - c) / denom
            if abs(delta) < 1.0 { subX += delta }
        }
    }
    return (subX, bestErr)
}

func measureLeftEdge(_ base: UnsafePointer<UInt8>, _ bpr: Int) -> Double {
    var colLum = [Double](repeating: 0, count: 120)
    for x in 46..<116 {
        var s = 0.0
        for y in 916..<944 {
            let off = y * bpr + x * 4
            s += 0.2126 * Double(base[off+2]) + 0.7152 * Double(base[off+1]) + 0.0722 * Double(base[off])
        }
        colLum[x] = s / 28.0
    }
    let bg = (colLum[46] + colLum[47] + colLum[48] + colLum[49] + colLum[50]) / 5.0
    let thresh = bg - 18.0
    for x in 50..<112 {
        if colLum[x] < thresh && colLum[x + 1] < thresh {
            let l0 = colLum[x - 1], l1 = colLum[x]
            let frac = (l0 - thresh) / max(1e-6, l0 - l1)
            return Double(x - 1) + max(0.0, min(1.0, frac))
        }
    }
    return -1.0
}

func measureTopEdge(_ base: UnsafePointer<UInt8>, _ bpr: Int) -> Double {
    var rowLum = [Double](repeating: 0, count: 900)
    for y in 862..<892 {
        var s = 0.0
        for x in 650..<730 {
            let off = y * bpr + x * 4
            s += 0.2126 * Double(base[off+2]) + 0.7152 * Double(base[off+1]) + 0.0722 * Double(base[off])
        }
        rowLum[y] = s / 80.0
    }
    let bg = (rowLum[862] + rowLum[863] + rowLum[864] + rowLum[865]) / 4.0
    let thresh = bg - 14.0
    for y in 866..<888 {
        if rowLum[y] < thresh && rowLum[y + 1] < thresh {
            let l0 = rowLum[y - 1], l1 = rowLum[y]
            let frac = (l0 - thresh) / max(1e-6, l0 - l1)
            return Double(y - 1) + max(0.0, min(1.0, frac))
        }
    }
    return -1.0
}

var framesOut: [[String: Any]] = []
var idx = 0

while let sample = trackOut.copyNextSampleBuffer() {
    guard let pb = CMSampleBufferGetImageBuffer(sample) else { continue }
    let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
    let unixMs = startUnixMs + pts * 1000.0
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    let w = CVPixelBufferGetWidth(pb)
    let bpr = CVPixelBufferGetBytesPerRow(pb)
    let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)

    if !refFrameCaptured && idx >= 2 {
        let restL = measureLeftEdge(base, bpr)
        let namesAndOffsets: [(String, Int)] = [
            ("finder",   Int(round(restL + 38))),
            ("terminal", Int(round(restL + 108))),
            ("vscode",   Int(round(restL + 178))),
            ("edge",     Int(round(restL + 248))),
            ("wechat",   Int(round(restL + 388))),
            ("safari",   Int(round(restL + 738))),
        ]
        for (nm, cx) in namesAndOffsets {
            templates.append(buildTemplate(name: nm, restCx: cx, base: base, bpr: bpr))
        }
        refFrameCaptured = true
    }

    let lx = measureLeftEdge(base, bpr)
    let ty = measureTopEdge(base, bpr)
    let ptr = pointerAt(unixMs)

    var row: [String: Any] = [
        "idx": idx,
        "ptsSec": pts,
        "unixMs": unixMs,
        "leftX": lx,
        "topY": ty,
        "passId": ptr.passId,
        "ptrActive": ptr.active,
        "ptrX": ptr.x,
        "ptrY": ptr.y,
    ]
    if refFrameCaptured {
        for tpl in templates {
            let (cx, mse) = matchTemplate(tpl, base: base, bpr: bpr, width: w,
                                          searchMin: tpl.restCx - 65, searchMax: tpl.restCx + 65)
            row["\(tpl.name)Cx"] = cx
            row["\(tpl.name)Mse"] = mse
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, .readOnly)
    framesOut.append(row)
    idx += 1
}

let outData = try JSONSerialization.data(withJSONObject: [
    "startUnixMs": startUnixMs,
    "passes": passes.map { p in [
        "id": p.id, "pad": p.pad,
        "startPtsSec": (p.startMs - startUnixMs) / 1000.0,
        "endPtsSec": (p.endMs - startUnixMs) / 1000.0,
        "durationMs": p.endMs - p.startMs,
        "startX": p.events.first!.x, "startY": p.events.first!.y,
        "endX": p.events.last!.x, "endY": p.events.last!.y,
    ] as [String: Any] },
    "frames": framesOut,
], options: [])
try outData.write(to: URL(fileURLWithPath: outPath))
print("Wrote \(framesOut.count) frames -> \(outPath)")
