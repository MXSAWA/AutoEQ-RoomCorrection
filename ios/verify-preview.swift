import Foundation
import CoreGraphics
import ImageIO

// Usage: verify-preview check <png> | stable <a> <b> | diff <a> <b>
func fail(_ m: String) -> Never {
    FileHandle.standardError.write((m + "\n").data(using: .utf8)!)
    exit(1)
}

let n = 48
let total = n * n

func sample(_ path: String) -> [UInt8] {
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

func check(_ path: String) {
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
    if pw >= 90 { fail("blank white image") }
    if pb >= 90 { fail("blank black image") }
    if pn < 40 { fail("not enough dark navy background") }
    if pt < 0.3 || pt > 30 { fail("teal accent proportion out of range") }
}

let a = CommandLine.arguments
if a.count == 3 && a[1] == "check" {
    check(a[2])
} else if a.count == 4 && a[1] == "stable" {
    let d = meanAbsDiff(lumaList(sample(a[2])), lumaList(sample(a[3])))
    print("framediff=\(d)")
    if d > 1.5 { fail("frames still changing") }
} else if a.count == 4 && a[1] == "diff" {
    let d = meanAbsDiff(lumaList(sample(a[2])), lumaList(sample(a[3])))
    print("pagediff=\(d)")
    if d < 3 { fail("images are effectively identical") }
} else {
    fail("usage: verify-preview check <png> | stable <a> <b> | diff <a> <b>")
}
