import AppKit

// Rasterize the master once, then downsample it for each standard macOS icon slot.
let source = URL(fileURLWithPath: CommandLine.arguments[1])
let iconset = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
guard let image = NSImage(contentsOf: source),
      let master = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    fatalError("Could not render \(source.path)")
}

try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
for points in [16, 32, 128, 256, 512] {
    for scale in 1...2 {
        let pixels = points * scale
        guard let canvas = CGContext(data: nil, width: pixels, height: pixels,
                                     bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            fatalError("Could not create \(pixels)-pixel image")
        }
        canvas.interpolationQuality = .high
        canvas.draw(master, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
        guard let raster = canvas.makeImage(),
              let png = NSBitmapImageRep(cgImage: raster).representation(using: .png, properties: [:]) else {
            fatalError("Could not encode \(pixels)-pixel image")
        }
        let suffix = scale == 2 ? "@2x" : ""
        let filename = "icon_\(points)x\(points)\(suffix).png"
        try png.write(to: iconset.appendingPathComponent(filename))
    }
}
