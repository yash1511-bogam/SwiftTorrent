// Draws the background of the disk image's window. Run it again after changing the design:
//   swift Scripts/dmg/draw-background.swift Scripts/dmg
import AppKit

let size = NSSize(width: 640, height: 400)
// Where make-dmg.py puts the icons' centres, from the top left.
let app = NSPoint(x: 170, y: 190)
let applications = NSPoint(x: 470, y: 190)

func draw(scale: CGFloat) -> NSBitmapImageRep {
  let image = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale), bitsPerSample: 8,
    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0)!
  image.size = size
  NSGraphicsContext.saveGraphicsState()
  NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
  defer { NSGraphicsContext.restoreGraphicsState() }

  // A soft gradient in plain rows. NSGradient adds noise to hide its steps, which here are too fine to
  // see and would make the file thirty times larger.
  let top = [0.965, 0.973, 0.984]
  let bottom = [0.882, 0.902, 0.933]
  let rows = Int(size.height * scale)
  for row in 0..<rows {
    let position = Double(row) / Double(rows - 1)
    let color = zip(top, bottom).map { CGFloat($0 + ($1 - $0) * position) }
    NSColor(srgbRed: color[0], green: color[1], blue: color[2], alpha: 1).setFill()
    NSRect(x: 0, y: size.height - CGFloat(row + 1) / scale, width: size.width, height: 1 / scale).fill()
  }

  // An arrow whose tail fades in, in the blue of the app's icon.
  let y = size.height - app.y
  let middle = (app.x + applications.x) / 2
  let start = middle - 42
  let end = middle + 42
  let blue = NSColor(srgbRed: 0.10, green: 0.53, blue: 0.82, alpha: 1)
  let shaft = NSBezierPath(roundedRect: NSRect(x: start, y: y - 3, width: end - start - 3, height: 6), xRadius: 3, yRadius: 3)
  NSGradient(starting: blue.withAlphaComponent(0), ending: blue)!.draw(in: shaft, angle: 0)
  let head = NSBezierPath()
  head.move(to: NSPoint(x: end - 19, y: y + 17))
  head.line(to: NSPoint(x: end - 2, y: y))
  head.line(to: NSPoint(x: end - 19, y: y - 17))
  head.lineWidth = 6
  head.lineCapStyle = .round
  head.lineJoinStyle = .round
  blue.setStroke()
  head.stroke()

  let style = NSMutableParagraphStyle()
  style.alignment = .center
  ("Drag SwiftTorrent into Applications to install it" as NSString).draw(
    in: NSRect(x: 0, y: 52, width: size.width, height: 22),
    withAttributes: [
      .font: NSFont.systemFont(ofSize: 14, weight: .medium), .paragraphStyle: style,
      .foregroundColor: NSColor(srgbRed: 0.33, green: 0.38, blue: 0.46, alpha: 1),
    ])
  return image
}

let folder = URL(filePath: CommandLine.arguments[1])
let both = NSImage(size: size)
both.addRepresentation(draw(scale: 1))
both.addRepresentation(draw(scale: 2))
// One file with both sizes, so it's sharp on every display.
try both.tiffRepresentation(using: .lzw, factor: 0)!.write(to: folder.appending(path: "background.tiff"))
