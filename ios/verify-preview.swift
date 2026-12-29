import Foundation
import CoreGraphics
import ImageIO

// Usage: verify-preview check <png> | check-report <png> | stable <a> <b> | diff <a> <b>
func fail(_ m: String) -> Never {
    FileHandle.standardError.write((m + "\n").data(using: .utf8)!)
    exit(1)
}

let n = 48
let total = n * n

func sample(_ path: String, side n: Int = 48) -> [UInt8] {
    let total = n * n
    let url = URL(fileURLWithPath: path) as CFURL
    guard let src = CGImageSourceCreateWithURL(url, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { fail("cannot decode PNG: \(path)") }
    var px = [UInt8](repeating: 0, count: total * 4)
    let side = CGFloat(n)
    let rect = CGRect(x: 0, y: 0, width: side, height: side)
    let space = CGColorSpaceCreateDeviceRGB()
    let info = CGImageAlphaInfo.premultipliedLast.rawValue
    let ok = px.withUnsafeMutableBytes { (buf: UnsafeMutableRawBufferPointer) -> Bool in
        guard let ctx = CGContext(data: buf.baseAddress, width: n, height: n, bitsPerComponent: 8,
                                  bytesPerRow: n * 4, space: space, bitmapInfo: info) else { return false }
        ctx.interpolationQuality = .medium
        ctx.draw(img, in: rect)
        return true
    }
    if !ok { fail("cannot render PNG: \(path)") }
    return px
}

func lumaList(_ px: [UInt8]) -> [Double] {
    let total = px.count / 4
    var out = [Double]()
    out.reserveCapacity(total)
    for i in 0..<total {
        let r = Double(px[i * 4])
        let g = Double(px[i * 4 + 1])
        let b = Double(px[i * 4 + 2])
        let lr: Double = 0.299 * r
        let lg: Double = 0.587 * g
        let lb: Double = 0.114 * b
        out.append(lr + lg + lb)
    }
    return out
}

func meanAbsDiff(_ a: [Double], _ b: [Double]) -> Double {
    var d = 0.0
    for i in 0..<a.count { d += abs(a[i] - b[i]) }
    return d / Double(a.count)
}

func check(_ path: String, report: Bool = false) {
    let px = sample(path)
    let l = lumaList(px)
    var white = 0, black = 0, navy = 0, teal = 0
    for i in 0..<total {
        let r = Int(px[i * 4])
        let g = Int(px[i * 4 + 1])
        let b = Int(px[i * 4 + 2])
        if l[i] > 245 { white += 1 }
        if l[i] < 10 { black += 1 }
        // Dark, blue-leaning background (deep navy), not pure black.
        let darkBlue = l[i] >= 10 && l[i] < 90 && b >= r && b > g - 10
        if darkBlue { navy += 1 }
        // Teal/cyan accent: green and blue clearly above red.
        let tealLike = g > 110 && b > 90 && g > r + 50 && b > r + 30
        if tealLike { teal += 1 }
    }
    let pw = Double(white) * 100.0 / Double(total)
    let pb = Double(black) * 100.0 / Double(total)
    let pn = Double(navy) * 100.0 / Double(total)
    let pt = Double(teal) * 100.0 / Double(total)
    print("white%=\(Int(pw)) black%=\(Int(pb)) navy%=\(Int(pn)) teal%=\(String(format: "%.1f", pt))")
    if pw >= 90 { fail("reject: blank white image (white%=\(Int(pw)))") }
    if pb >= 90 { fail("reject: blank black image (black%=\(Int(pb)))") }
    if pn < 40 { fail("reject: not enough dark navy background (navy%=\(Int(pn)))") }
    if pt > 30 { fail("reject: teal accent oversaturated (teal%=\(String(format: "%.1f", pt)))") }
    if report {
        checkReportContent(path)
    } else if pt < 0.3 {
        fail("reject: teal accent proportion too low (teal%=\(String(format: "%.1f", pt)))")
    }
}

// Report page has small chart markers instead of large buttons: inspect a high-resolution
// sample of the middle band (12%-88% of height) for orange targets, mint/cyan points and text.
func checkReportContent(_ path: String) {
    let side = 384
    let px = sample(path, side: side)
    var orange = 0, teal = 0, bright = 0
    for y in Int(Double(side) * 0.12)..<Int(Double(side) * 0.88) {
        for x in 0..<side {
            let i = (y * side + x) * 4
            let r = Int(px[i]), g = Int(px[i + 1]), b = Int(px[i + 2])
            let luma = (299 * r + 587 * g + 114 * b) / 1000
            if luma > 130 { bright += 1 }
            if r > 145 && r > g + 24 && g > b + 25 { orange += 1 }
            if g > 110 && b > 90 && g > r + 50 && b > r + 30 { teal += 1 }
        }
    }
    print("report content: orange=\(orange) teal=\(teal) bright=\(bright)")
    if orange < 12 { fail("reject: chart target markers (orange) missing: \(orange) px < 12") }
    if teal < 12 { fail("reject: chart measurement points (mint/cyan) missing: \(teal) px < 12") }
    if bright < 400 { fail("reject: too little bright text/lines in chart area: \(bright) px < 400") }
}

let a = CommandLine.arguments
if a.count == 3 && a[1] == "check" {
    check(a[2])
} else if a.count == 3 && a[1] == "check-report" {
    check(a[2], report: true)
} else if a.count == 4 && a[1] == "stable" {
    let d = meanAbsDiff(lumaList(sample(a[2])), lumaList(sample(a[3])))
    print("framediff=\(d)")
    if d > 1.5 { fail("reject: frames still changing (framediff=\(d))") }
} else if a.count == 4 && a[1] == "diff" {
    let d = meanAbsDiff(lumaList(sample(a[2])), lumaList(sample(a[3])))
    print("pagediff=\(d)")
    if d < 3 { fail("reject: images are effectively identical (pagediff=\(d))") }
} else {
    fail("usage: verify-preview check <png> | check-report <png> | stable <a> <b> | diff <a> <b>")
}
