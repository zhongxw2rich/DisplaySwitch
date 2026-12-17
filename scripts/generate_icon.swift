import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

let outputPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.icns"

func renderCGImage(pixelSize: Int) -> CGImage? {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelSize,
        pixelsHigh: pixelSize,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )
    guard let rep else { return nil }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    let s = CGFloat(pixelSize)
    let pad = s * 0.09
    let bgRect = NSRect(x: pad, y: pad, width: s - pad * 2, height: s - pad * 2)
    let radius = bgRect.width * 0.225

    let path = NSBezierPath(roundedRect: bgRect, xRadius: radius, yRadius: radius)
    let gradient = NSGradient(colors: [
        NSColor(calibratedRed: 0.11, green: 0.46, blue: 0.96, alpha: 1.0),
        NSColor(calibratedRed: 0.06, green: 0.18, blue: 0.48, alpha: 1.0)
    ])
    gradient?.draw(in: path, angle: -65)

    NSColor(calibratedWhite: 1.0, alpha: 0.22).setStroke()
    path.lineWidth = max(1.0, s * 0.012)
    path.stroke()

    if let sym = NSImage(systemSymbolName: "display.2", accessibilityDescription: nil) {
        let cfg = NSImage.SymbolConfiguration(pointSize: s * 0.42, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(hierarchicalColor: .white))
        if let colored = sym.withSymbolConfiguration(cfg) {
            let imgSize = colored.size
            let drawRect = NSRect(
                x: (s - imgSize.width) / 2.0,
                y: (s - imgSize.height) / 2.0,
                width: imgSize.width,
                height: imgSize.height
            )
            colored.draw(in: drawRect)
        }
    }

    NSGraphicsContext.restoreGraphicsState()
    return rep.cgImage
}

let sizes = [16, 32, 64, 128, 256, 512, 1024]
let outURL = URL(fileURLWithPath: outputPath)
if let dest = CGImageDestinationCreateWithURL(outURL as CFURL, "com.apple.icns" as CFString, sizes.count, nil) {
    for px in sizes {
        if let img = renderCGImage(pixelSize: px) {
            CGImageDestinationAddImage(dest, img, nil)
        }
    }
    CGImageDestinationFinalize(dest)
}
