// Erzeugt die App-Icons.
//   swift scripts/make_icon.swift       → macOS: RokidSBS3DViewer/Assets.xcassets/AppIcon.appiconset
//   swift scripts/make_icon.swift ios   → iOS: RMax2SBS3DViewer-iOS/Assets.xcassets/AppIcon.appiconset
// Das iOS-Icon füllt die ganze Fläche und hat keinen Alphakanal (App Store verlangt das);
// die abgerundeten Ecken setzt iOS selbst.
import AppKit

let forIOS = CommandLine.arguments.dropFirst().first == "ios"
let out = URL(fileURLWithPath: forIOS
    ? "RMax2SBS3DViewer-iOS/Assets.xcassets/AppIcon.appiconset"
    : "RokidSBS3DViewer/Assets.xcassets/AppIcon.appiconset")

func render(_ px: Int, fullBleed: Bool = false) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                               isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext

    // macOS-Icon-Raster: 824/1024 Inhaltsfläche, Eckenradius ~185/1024.
    // iOS: volle Fläche, eckig.
    let inset = fullBleed ? 0 : s * 100 / 1024
    let body = CGRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let radius = fullBleed ? 0 : body.width * 0.225
    let shape = CGPath(roundedRect: body, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // Hintergrund: dunkler Verlauf.
    ctx.saveGState()
    ctx.addPath(shape); ctx.clip()
    let bg = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [
        CGColor(red: 0.16, green: 0.18, blue: 0.28, alpha: 1),
        CGColor(red: 0.05, green: 0.06, blue: 0.10, alpha: 1),
    ] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(bg, start: CGPoint(x: 0, y: body.maxY), end: CGPoint(x: 0, y: body.minY), options: [])

    // Zwei Brillengläser (links rot, rechts cyan) mit Steg – SBS/Stereo-Motiv.
    let lensW = body.width * 0.34, lensH = body.width * 0.26
    let cy = body.midY
    let gap = body.width * 0.04
    let left = CGRect(x: body.midX - gap / 2 - lensW, y: cy - lensH / 2, width: lensW, height: lensH)
    let right = CGRect(x: body.midX + gap / 2, y: cy - lensH / 2, width: lensW, height: lensH)
    let lr = lensH * 0.38

    ctx.setBlendMode(.screen)
    for (rect, color) in [(left, CGColor(red: 1.0, green: 0.22, blue: 0.30, alpha: 0.95)),
                          (right, CGColor(red: 0.10, green: 0.85, blue: 1.0, alpha: 0.95))] {
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: lr, cornerHeight: lr, transform: nil))
        ctx.setFillColor(color)
        ctx.fillPath()
    }
    ctx.setBlendMode(.normal)

    // Rahmen + Steg.
    ctx.setStrokeColor(CGColor(gray: 0.95, alpha: 1))
    ctx.setLineWidth(body.width * 0.028)
    for rect in [left, right] {
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: lr, cornerHeight: lr, transform: nil))
    }
    ctx.move(to: CGPoint(x: left.maxX, y: cy + lensH * 0.15))
    ctx.addQuadCurve(to: CGPoint(x: right.minX, y: cy + lensH * 0.15),
                     control: CGPoint(x: body.midX, y: cy + lensH * 0.32))
    ctx.strokePath()

    // "3D"-Schriftzug unten.
    let font = NSFont.systemFont(ofSize: body.width * 0.17, weight: .heavy)
    let text = NSAttributedString(string: "3D", attributes: [
        .font: font, .foregroundColor: NSColor(white: 0.95, alpha: 1),
    ])
    let ts = text.size()
    text.draw(at: CGPoint(x: body.midX - ts.width / 2, y: body.minY + body.height * 0.10))
    ctx.restoreGState()

    NSGraphicsContext.restoreGraphicsState()
    return fullBleed ? opaquePNG(rep.cgImage!) : rep.representation(using: .png, properties: [:])!
}

/// Schreibt ein Bild als PNG ohne Alphakanal (RGB, deckend).
func opaquePNG(_ image: CGImage) -> Data {
    let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                        bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    let data = NSMutableData()
    let dest = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
    CGImageDestinationFinalize(dest)
    return data as Data
}

if forIOS {
    try! render(1024, fullBleed: true).write(to: out.appendingPathComponent("icon_1024.png"))
    print("iOS-AppIcon erzeugt: \(out.path)")
    exit(0)
}

var images: [[String: String]] = []
for pt in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon_\(pt)x\(pt)\(scale == 2 ? "@2x" : "").png"
        try! render(pt * scale).write(to: out.appendingPathComponent(name))
        images.append(["idiom": "mac", "size": "\(pt)x\(pt)", "scale": "\(scale)x", "filename": name])
    }
}
let contents: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
let json = try! JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
try! json.write(to: out.appendingPathComponent("Contents.json"))
print("AppIcon erzeugt: \(out.path)")
