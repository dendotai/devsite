// Renders AppIcon.svg into an .iconset folder for iconutil. Usage: swift icon.swift <AppIcon.svg> <iconset dir>
import AppKit

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("icon.swift: \(message)\n".utf8))
    exit(1)
}

guard let svg = NSImage(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])) else {
    fail("cannot read \(CommandLine.arguments[1])")
}

let dir = CommandLine.arguments[2]
try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = base * scale
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0,
        ) else { fail("cannot make a \(pixels)px bitmap") }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        svg.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
        NSGraphicsContext.current = nil
        let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
        guard let png = rep.representation(using: .png, properties: [:]) else { fail("cannot encode \(name)") }
        try png.write(to: URL(fileURLWithPath: "\(dir)/\(name)"))
    }
}
