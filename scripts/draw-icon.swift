import SwiftUI
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let input = URL(fileURLWithPath: CommandLine.arguments[1])
let folder = URL(fileURLWithPath: CommandLine.arguments[2])
guard let source = CGImageSourceCreateWithURL(input as CFURL, nil),
      let artwork = CGImageSourceCreateImageAtIndex(source, 0, nil),
      artwork.width == artwork.height, artwork.width >= 1024 else {
    fatalError("Sweep 需要至少 1024 × 1024 的方形 PNG 原稿。")
}
let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
func canvas(_ size: Int) -> CGContext {
    CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
              space: rgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}
let master = canvas(1024)
let plate = CGRect(x: 90, y: 90, width: 844, height: 844)
let mask = RoundedRectangle(cornerRadius: 185, style: .continuous).path(in: plate).cgPath
master.saveGState()
master.setShadow(offset: CGSize(width: 0, height: -9), blur: 16, color: CGColor(gray: 0, alpha: 0.23))
master.addPath(mask)
master.setFillColor(CGColor(gray: 1, alpha: 1))
master.fillPath()
master.restoreGState()
master.addPath(mask)
master.clip()
master.interpolationQuality = .high
master.draw(artwork, in: plate)
let image = master.makeImage()!
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = points * scale
        let context = canvas(pixels)
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
        let suffix = scale == 2 ? "@2x.png" : ".png"
        let url = folder.appendingPathComponent("icon_\(points)x\(points)" + suffix)
        guard let output = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { fatalError("无法写入图标") }
        CGImageDestinationAddImage(output, context.makeImage()!, nil)
        guard CGImageDestinationFinalize(output) else { fatalError("图标写入失败") }
    }
}
