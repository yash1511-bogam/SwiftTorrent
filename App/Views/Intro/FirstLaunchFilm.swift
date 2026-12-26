import SwiftUI

/// The animation a new install opens with, drawn for any moment of it.
///
/// A small gold arrow drops in and dives, the icon's colours flood in behind it, and the flood opens into a
/// tunnel of arrows. The last arrow has the background's own colour: it carries everything else off the
/// screen, so the icon ends up alone. Then a pen writes the welcome.
struct FirstLaunchFilm {
  /// Shrinking from the whole screen into the main window, in the film's own coordinates.
  struct Handoff {
    /// 0…1, at an even pace.
    var progress: CGFloat
    var window: CGRect
    /// The same arrow in the main window's empty list.
    var arrow: CGRect?
  }

  /// When the icon has arrived and the writing is about to begin, which is where Skip goes.
  static let arrives: TimeInterval = 8.2
  static let ends = Handwriting.ends + 0.1
  /// Any moment after everything has come to rest.
  static let rest = ends + 1

  let size: CGSize
  let isDark: Bool

  private typealias Tone = ArrowArtwork.Tone
  private var width: CGFloat { size.width }
  private var height: CGFloat { size.height }
  private var ground: Color { isDark ? Color(red: 0.02, green: 0.02, blue: 0.027) : .white }
  private var ink: Color { isDark ? .white : Color(red: 0.043, green: 0.043, blue: 0.051) }

  func draw(_ context: GraphicsContext, at time: TimeInterval, handoff: Handoff? = nil) {
    if let handoff { return draw(context, handoff) }
    let screen = Path(CGRect(origin: .zero, size: size))
    context.fill(screen, with: .color(ground))
    if time < Self.flooded {
      flood(context, time)
    } else if time < 6.6 {
      // The last colour stays until the tunnel fills the screen.
      context.fill(screen, with: .color(flat(ArrowArtwork.layers[5]).color))
    }
    herald(context, time)
    dive(context, time)
    shine(context, time)
    write(context, time)
  }

  // MARK: Easing

  /// How far `time` is from `start` to `end`, 0…1.
  private func part(_ time: TimeInterval, _ start: TimeInterval, _ end: TimeInterval) -> CGFloat {
    CGFloat(min(1, max(0, (time - start) / (end - start))))
  }
  private func mix(_ a: CGFloat, _ b: CGFloat, _ k: CGFloat) -> CGFloat { a + (b - a) * k }
  private func ease(_ k: CGFloat) -> CGFloat { k < 0.5 ? 4 * k * k * k : 1 - pow(2 - 2 * k, 3) / 2 }

  // MARK: Arrows

  // The icon's artwork: every layer shrinks towards one point.
  private static let meeting = CGPoint(x: 512, y: 764)
  private static let top: CGFloat = 192
  private static let tall: CGFloat = 616

  /// The finished icon: how tall it is, and where its layers meet.
  private var icon: (height: CGFloat, meeting: CGPoint) {
    let tall = min(height * 0.40, width * 0.6)
    return (tall, CGPoint(x: width / 2, y: height * 0.34 + tall * ((Self.meeting.y - Self.top) / Self.tall - 0.5)))
  }

  /// A layer's colour where it's so close that its gradient can't be seen.
  private func flat(_ layer: ArrowArtwork.Layer) -> Tone { blend(layer.top, layer.bottom, 0.92) }
  private func blend(_ a: Tone, _ b: Tone, _ k: Double) -> Tone {
    Tone(red: a.red + (b.red - a.red) * k, green: a.green + (b.green - a.green) * k, blue: a.blue + (b.blue - a.blue) * k)
  }
  private func dim(_ tone: Tone, _ k: Double) -> Tone { Tone(red: tone.red * k, green: tone.green * k, blue: tone.blue * k) }

  private func place(_ context: GraphicsContext, _ point: CGPoint, _ scale: CGSize, _ turn: CGFloat) -> GraphicsContext {
    var context = context
    context.translateBy(x: point.x, y: point.y)
    if turn != 0 { context.rotate(by: .radians(turn)) }
    context.scaleBy(x: scale.width, y: scale.height)
    context.translateBy(x: -Self.meeting.x, y: -Self.meeting.y)
    return context
  }

  /// One arrow whose layers would meet at `point`. `scale` is in points for each unit of the artwork.
  private func arrow(
    _ context: GraphicsContext, _ colors: (top: Tone, bottom: Tone), at point: CGPoint, scale: CGFloat, stretch: CGFloat = 1,
    turn: CGFloat = 0, opacity: CGFloat = 1, edge: Double = 0.34, edgeWidth: CGFloat = 1.6, shade: Double = 0
  ) {
    guard scale > 0, opacity > 0 else { return }
    // A soft shade on whatever is behind it, like cut paper.
    if shade > 0 {
      for (grow, dark) in [(1.055, 0.10), (1.028, 0.16)] {
        let wide = scale * grow
        let shadow = place(context, CGPoint(x: point.x, y: point.y + scale * 6), CGSize(width: wide, height: wide), turn)
        shadow.fill(ArrowArtwork.outline, with: .color(.black.opacity(dark * shade)))
      }
    }
    var placed = place(context, point, CGSize(width: scale / stretch.squareRoot(), height: scale * stretch), turn)
    placed.opacity *= opacity
    if scale * Self.tall > height * 4 {
      placed.fill(ArrowArtwork.outline, with: .color(blend(colors.top, colors.bottom, 0.92).color))
    } else {
      placed.fill(
        ArrowArtwork.outline,
        with: .linearGradient(
          Gradient(colors: [colors.top.color, colors.bottom.color]), startPoint: CGPoint(x: 0, y: Self.top),
          endPoint: CGPoint(x: 0, y: Self.top + Self.tall)))
    }
    if edge > 0 { placed.stroke(ArrowArtwork.outline, with: .color(.white.opacity(edge)), lineWidth: min(5, edgeWidth / scale)) }
  }

  // MARK: Scenes

  /// One gold arrow drops in, waits a moment, and dives.
  private func herald(_ context: GraphicsContext, _ time: TimeInterval) {
    guard time > 0.25, time < 1.78 else { return }
    let gold = ArrowArtwork.layers[5], tall = min(width, height) * 0.13, scale = tall / Self.tall
    let drop = part(time, 0.25, 1.15), coil = sin(part(time, 1.12, 1.42) * .pi / 2), go = part(time, 1.40, 1.78)
    let landed = 1 - exp(-6.5 * drop) * cos(1.5 * .pi * drop)
    let y = mix(-tall * 1.2, height * 0.5, landed) - coil * tall * 0.34 * (1 - go) + go * go * go * (height * 0.75 + tall)
    let speed = go * go
    if speed > 0.02 {
      for ghost in stride(from: CGFloat(7), to: 0, by: -1) {
        arrow(
          context, (gold.top, gold.bottom), at: CGPoint(x: width / 2, y: y - ghost * tall * 0.44 * speed), scale: scale * (1 - ghost * 0.03),
          opacity: 0.16 * (1 - ghost / 8) * min(1, speed * 3), edge: 0)
      }
    }
    arrow(
      context, (gold.top, gold.bottom), at: CGPoint(x: width / 2, y: y), scale: scale, stretch: 1 - coil * 0.16 * (1 - go) + speed * 0.55)
  }

  /// When each colour starts to pour in, faster and faster.
  private static let pours: [TimeInterval] = [1.52, 2.00, 2.42, 2.78, 3.08, 3.34]
  private static let flooded: TimeInterval = 4.4

  private func flood(_ context: GraphicsContext, _ time: TimeInterval) {
    let scale = max(width / 300, height / 390) * 2.7  // fills the screen once it has landed
    let covering = Self.pours.lastIndex { time > $0 + 1 } ?? 0
    for index in covering..<Self.pours.count where time > Self.pours[index] {
      let layer = ArrowArtwork.layers[index], fallen = 1 - pow(1 - part(time, Self.pours[index], Self.pours[index] + 1), 2.6)
      arrow(
        context, (layer.top, layer.bottom),
        at: CGPoint(x: width / 2, y: mix(-height * 0.10, height + max(height, width * 0.62) * 1.02, fallen)), scale: scale,
        turn: sin(CGFloat(index) * 2.1) * 0.05 * (1 - fallen), edge: 0.30, shade: 1)
    }
  }

  /// How large the arrow `depth` layers in is. The icon's own spacing carries on in both directions.
  private func scale(at depth: CGFloat) -> CGFloat {
    let layers = ArrowArtwork.layers
    if depth <= 0 { return pow(1.262, -depth) }
    if depth >= 5 { return layers[5].scale * pow(0.64, depth - 5) }
    let index = Int(depth), a = layers[index].scale, b = layers[index + 1].scale
    return a * pow(b / a, depth - CGFloat(index))
  }

  /// The flood opens into a tunnel, and the tunnel into the icon. Arrow -1 has the background's colour.
  private func dive(_ context: GraphicsContext, _ time: TimeInterval) {
    let begins = 3.72, lands = 8.35, first = -25, progress = part(time, begins, lands)
    guard progress > 0 else { return }
    let icon = icon, unit = icon.height / Self.tall
    let ahead = 38 * pow(1 - pow(progress, 1.22), 3)
    let point = CGPoint(x: icon.meeting.x, y: mix(height * 0.5, icon.meeting.y, ease(part(time, 5.6, lands - 0.2))))
    let leaving = 22 * pow(part(time, 6.15, 7.75), 2.2), calm = 1 - ease(part(time, 5.6, 7.6)), sway = sin(time * 1.25) * 0.13 * calm
    let settle = 1 + sin(part(time, lands - 0.55, lands + 0.35) * .pi) * 0.05
    func position(_ number: Int) -> (depth: CGFloat, scale: CGFloat, turn: CGFloat) {
      let depth = CGFloat(number) + ahead - (number < 0 ? leaving : 0)
      return (depth, scale(at: depth) * unit * (number < 0 ? 1 : settle), sway * min(1.6, max(0, 1 - depth / 10)))
    }
    // Whatever is behind an arrow that fills the screen needn't be drawn.
    let nearest = (first...0).last { number in
      let place = position(number)
      return covers(point, place.scale, place.turn)
    }
    for number in (nearest ?? first)...5 {
      let (depth, scale, turn) = position(number)
      guard scale * Self.tall > 1.5 else { continue }
      let opacity = min(1, (scale * Self.tall - 1.5) / 8)
      if number == -1 {
        let hole = place(context, point, CGSize(width: scale, height: scale), turn)
        hole.fill(ArrowArtwork.outline, with: .color(ground.opacity(opacity)))
        continue
      }
      let layer = ArrowArtwork.layers[number < 0 ? (((number + 1) % 6) + 6) % 6 : number]
      let far = mix(1, 0.42, min(1, max(0, (depth - 4) / 9)))
      let light = number < 0 ? far : mix(far, 1, ease(part(time, 6.4, 7.6)))
      arrow(
        context, (dim(layer.top, light), dim(layer.bottom, light)), at: point, scale: scale, turn: turn, opacity: opacity,
        edge: scale * Self.tall > height * 2.6 ? 0 : 0.34, shade: number < 0 ? 1 : number == 0 ? calm : calm * 0.9 + 0.1)
    }
  }

  private func covers(_ point: CGPoint, _ scale: CGFloat, _ turn: CGFloat) -> Bool {
    let c = cos(turn), s = sin(turn)
    return [CGPoint(x: 0, y: 0), CGPoint(x: width, y: 0), CGPoint(x: 0, y: height), CGPoint(x: width, y: height)].allSatisfy { corner in
      let x = (corner.x - point.x) / scale, y = (corner.y - point.y) / scale
      return ArrowArtwork.outline.contains(CGPoint(x: Self.meeting.x + x * c + y * s, y: Self.meeting.y - x * s + y * c))
    }
  }

  /// Light passes over the finished icon.
  private func shine(_ context: GraphicsContext, _ time: TimeInterval) {
    let progress = part(time, 8.45, 9.75)
    guard progress > 0, progress < 1 else { return }
    let scale = icon.height / Self.tall, y = mix(Self.top - 260, Self.top + Self.tall + 260, ease(progress))
    var light = place(context, icon.meeting, CGSize(width: scale, height: scale), 0)
    light.clip(to: ArrowArtwork.outline)
    light.blendMode = .overlay
    light.fill(
      Path(CGRect(x: 0, y: 0, width: 1024, height: 1024)),
      with: .linearGradient(
        Gradient(colors: [.white.opacity(0), .white.opacity(0.55), .white.opacity(0)]), startPoint: CGPoint(x: 0, y: y - 150),
        endPoint: CGPoint(x: 90, y: y + 150)))
  }

  /// The pen writes the welcome.
  private func write(_ context: GraphicsContext, _ time: TimeInterval) {
    guard time > Handwriting.begins else { return }
    let bounds = Handwriting.bounds, wide = min(width * 0.62, height * 1.04), scale = wide / bounds.width
    var pen = context
    pen.translateBy(x: width / 2 - wide / 2, y: height * 0.735)
    pen.scaleBy(x: scale, y: scale)
    pen.translateBy(x: -bounds.minX, y: 0)
    for stroke in Handwriting.strokes where time > stroke.start {
      let k = part(time, stroke.start, stroke.start + stroke.duration), drawn = k < 0.5 ? 2 * k * k : 1 - 2 * (1 - k) * (1 - k)
      var line = pen
      line.opacity *= min(1, (time - stroke.start) / 0.09)
      line.stroke(
        k < 1 ? stroke.path.trimmedPath(from: 0, to: drawn) : stroke.path, with: .color(ink),
        style: StrokeStyle(lineWidth: Handwriting.penWidth, lineCap: .round, lineJoin: .round))
    }
  }

  // MARK: Into the app

  /// The screen shrinks to the main window while the icon glides to its place in the empty list; then the
  /// real window, which has been behind it all along, shows through.
  private func draw(_ context: GraphicsContext, _ handoff: Handoff) {
    let moved = CGFloat(UnitCurve.bezier(startControlPoint: UnitPoint(x: 0.42, y: 0), endControlPoint: UnitPoint(x: 0.12, y: 1)).value(at: handoff.progress))
    let time = TimeInterval(handoff.progress), window = handoff.window
    let card = CGRect(
      x: mix(0, window.minX, moved), y: mix(0, window.minY, moved), width: mix(width, window.width, moved),
      height: mix(height, window.height, moved))
    var ground = context
    ground.opacity = 1 - part(time, 0.66, 0.98)
    ground.fill(Path(roundedRect: card, cornerRadius: 26 * min(1, moved * 3), style: .continuous), with: .color(self.ground))

    // The writing lifts away first.
    var writing = context
    writing.opacity = 1 - part(time, 0, 0.26)
    writing.translateBy(x: 0, y: -height * 0.03 * part(time, 0, 0.3))
    if writing.opacity > 0 { write(writing, Self.rest) }

    let icon = icon, target = handoff.arrow ?? CGRect(x: window.midX - 32, y: window.midY - 96, width: 64, height: 64)
    let tall = mix(icon.height, target.height, moved), offset = (Self.meeting.y - Self.top) / Self.tall - 0.5
    let start = icon.meeting.y - icon.height * offset  // the middle of the arrow
    let point = CGPoint(x: mix(width / 2, target.midX, moved), y: mix(start, target.midY, moved) + tall * offset)
    for layer in ArrowArtwork.layers {
      arrow(
        context, (layer.top, layer.bottom), at: point, scale: tall / Self.tall * layer.scale,
        opacity: 1 - part(time, handoff.arrow == nil ? 0.5 : 0.86, 1), edge: Double(mix(0.34, 0.28, moved)), edgeWidth: mix(1.6, 0.58, moved))
    }
  }
}
