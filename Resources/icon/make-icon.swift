// Pads the source art to Apple's icon grid (824 px body on a 1024 canvas) and writes icon_1024.png.
import AppKit
let args = CommandLine.arguments
let src = NSImage(contentsOfFile: args[1])!
let rep = NSBitmapImageRep(data: src.tiffRepresentation!)!
let corner = rep.colorAt(x: 4, y: 4)!
print("corner alpha:", corner.alphaComponent)
let out = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024, bitsPerSample: 8,
    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: out)
NSGraphicsContext.current!.imageInterpolation = .high
let body = NSRect(x: 100, y: 100, width: 824, height: 824)
// Clip to a rounded rect so any opaque corners in the source are removed.
NSBezierPath(roundedRect: body, xRadius: 185, yRadius: 185).addClip()
src.draw(in: body.insetBy(dx: -6, dy: -6))
NSGraphicsContext.restoreGraphicsState()
try! out.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: args[2]))
