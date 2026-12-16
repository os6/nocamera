// Draws nocamera's app icon as an iconset folder: a black tile, the screen's light coming down from the top edge,
// and a color (the red Santa hat from the README) lit by it. Then:
//
//   swiftc make-icon.swift -o make-icon && ./make-icon AppIcon.iconset
//   iconutil -c icns AppIcon.iconset -o AppIcon.icns
import AppKit

func render(_ px: Int) -> NSBitmapImageRep {
  let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                             samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                             bytesPerRow: 0, bitsPerPixel: 0)!
  NSGraphicsContext.saveGraphicsState()
  NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
  let c = NSGraphicsContext.current!.cgContext
  let s = CGFloat(px), body = s * 0.8047, x0 = (s - body) / 2     // Apple's template: an 824 tile in a 1024 canvas
  let tile = CGRect(x: x0, y: x0, width: body, height: body)
  let space = CGColorSpaceCreateDeviceRGB()

  c.addPath(CGPath(roundedRect: tile, cornerWidth: body * 0.2237, cornerHeight: body * 0.2237, transform: nil))
  c.clip()

  // the tile: near-black, a little lighter at the top
  let bg = CGGradient(colorsSpace: space, colors: [CGColor(gray: 0.13, alpha: 1), CGColor(gray: 0.0, alpha: 1)] as CFArray, locations: [0, 1])!
  c.drawLinearGradient(bg, start: CGPoint(x: s / 2, y: tile.maxY), end: CGPoint(x: s / 2, y: tile.minY), options: [])

  // the light: a wide, soft band from the top edge, brightest at the edge and fading down the tile
  c.saveGState()
  c.translateBy(x: s / 2, y: tile.maxY)
  c.scaleBy(x: 1, y: 0.42)
  let glow = CGGradient(colorsSpace: space, colors: [CGColor(gray: 1, alpha: 0.97), CGColor(gray: 1, alpha: 0.5), CGColor(gray: 1, alpha: 0)] as CFArray, locations: [0, 0.3, 1])!
  c.drawRadialGradient(glow, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: body * 0.85, options: [])
  c.restoreGState()

  // the color, lit from above: a rounded swatch in the middle of the tile
  let side = body * 0.42
  let swatch = CGRect(x: s / 2 - side / 2, y: tile.midY - side * 0.55, width: side, height: side)
  c.setFillColor(CGColor(red: 0xD4 / 255, green: 0x2E / 255, blue: 0x3F / 255, alpha: 1))
  c.addPath(CGPath(roundedRect: swatch, cornerWidth: body * 0.07, cornerHeight: body * 0.07, transform: nil))
  c.fillPath()

  NSGraphicsContext.restoreGraphicsState()
  return rep
}

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset"
try! FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
// the names iconutil expects: each size at 1x and 2x
let sizes: [(name: String, px: Int)] = [
  ("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128), ("128x128@2x", 256),
  ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024),
]
for s in sizes {
  let data = render(s.px).representation(using: .png, properties: [:])!
  try! data.write(to: URL(fileURLWithPath: "\(out)/icon_\(s.name).png"))
}
print("wrote \(sizes.count) pngs to \(out)")
