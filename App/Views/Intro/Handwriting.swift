import SwiftUI

/// "Welcome to Swirl" as pen strokes, for the first launch.
///
/// The small letters and the S follow the centre lines of Borel by Rosalie Wagner (SIL Open Font License),
/// leaned forward and written with a round pen; the W and the finishing strokes are drawn to match.
enum Handwriting {
  struct Stroke: Sendable {
    /// The middle of the pen's line, y down, in the font's units.
    let path: Path
    let start: TimeInterval
    let duration: TimeInterval
  }

  /// When the pen first touches down, and how wide its line is.
  static let begins: TimeInterval = 8.5
  static let penWidth: CGFloat = 71

  static let strokes: [Stroke] = {
    // Each stroke gathers speed and slows down by itself, and the next begins just before it ends.
    var start = begins
    return outlines.map { points in
      var path = Path()
      path.addLines(points)
      let length = zip(points, points.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
      let duration = 0.16 + pow(length / 4.4, 0.8) / 240
      defer { start += duration - min(0.1, duration * 0.3) }
      return Stroke(path: path, start: start, duration: duration)
    }
  }()

  /// When the last stroke is done.
  static let ends = strokes.map { $0.start + $0.duration }.max() ?? begins

  /// Everything the pen covers, including its width.
  static let bounds = strokes.reduce(CGRect.null) { $0.union($1.path.boundingRect) }.insetBy(dx: -penWidth / 2, dy: -penWidth / 2)

  // MARK: Letters

  // Points are "x,y" with y up. A "!" marks a turn where the pen comes back the way it came; it passes through
  // every other point smoothly.
  private static let e = """
    90,52 180,102 262,172 334,250 368,330 352,400 300,440 240,440 185,408 148,350 132,280 134,200 \
    160,120 212,64 285,38
    """
  private static let l = """
    20,55 110,112 195,190 268,272 328,365 372,475 398,580 410,700 404,810 375,892 318,936 250,930 \
    196,885 172,805 165,680 165,420 166,200 182,115 222,62 285,38
    """
  private static let c = """
    10,55 88,112 134,190 146,290 184,378 244,425 318,438 392,404! 318,438 244,425 184,378 146,290 \
    142,190 172,104 238,50 320,34
    """
  private static let o = """
    10,55 92,112 138,190 150,292 188,378 252,426 326,438! 252,426 188,378 150,292 144,192 172,106 \
    236,50 322,34 410,52 472,108 500,200 492,300 448,384 386,428 326,438
    """

  /// Letters and joins with how far along the line each one is.
  private static let written: [[(points: String, x: CGFloat)]] = [
    // W
    [
      ("""
        20,520 62,612 130,676 206,672 246,600 256,480 262,300 288,130 360,48 448,52 530,130 592,270 \
        632,450 640,490! 636,330 652,150 716,52 808,48 896,130 958,280 996,460 1026,600 1078,676 \
        1148,690 1206,640
        """, 0),
    ],
    // elcome
    [
      ("30,40", 1070),
      (e, 1070),
      (l, 1512),
      (c, 1955),
      (o, 2416),
      ("""
        372,392 440,362 520,372 610,412 690,440 752,422 782,360 786,240 786,45! 790,240 814,338 866,408 \
        940,440 1012,430 1062,380 1078,300 1080,45! 1084,240 1108,338 1162,408 1236,440 1306,430 \
        1350,378 1362,290 1362,150 1384,80 1440,40
        """, 2416),
      (e, 3885),
      ("372,44 462,92 530,160", 3885),
    ],
    // to
    [
      ("70,62 140,140 182,280 202,470 208,690! 202,470 198,280 206,150 244,74 310,40", 4660),
      (o, 5033),
      ("384,398 462,366 552,372 640,416", 5033),
    ],
    // the bar of the t
    [
      ("70,528 210,534 372,532", 4660),
    ],
    // S
    [
      ("""
        486,590 440,652 360,690 262,688 180,650 136,580 140,496 196,418 300,366 404,322 468,250 474,160 \
        424,82 336,38 236,44 156,88 110,160
        """, 5960),
    ],
    // wirl
    [
      ("""
        56,322 110,400 178,440 246,424 286,350 296,230 306,130 344,62 416,38 492,66 540,140 562,240 \
        568,330! 560,220 576,116 628,52 704,38 776,82 820,180 834,300 816,392 776,430 752,396 784,356 \
        864,356 960,392 1056,430
        """, 6470),
      ("100,428! 104,300 110,170 136,88 196,42", 7450),
      ("""
        60,56 126,130 166,250 190,390 186,486! 222,436 290,428 366,436 414,392 426,300 428,180 448,96 \
        506,44
        """, 7683),
      (l, 8256),
      ("372,44 474,86 560,168", 8256),
    ],
    // the dot
    [
      ("118,640 122,641", 7450),
    ],
  ]

  private struct Point {
    var x: CGFloat, y: CGFloat
    var isTurn: Bool

    init(x: CGFloat, y: CGFloat, isTurn: Bool = false) { (self.x, self.y, self.isTurn) = (x, y, isTurn) }

    init(_ text: Substring, offset: CGFloat) {
      let numbers = text.split(whereSeparator: { $0 == "," || $0 == "!" }).map { CGFloat(Double($0) ?? 0) }
      self.init(x: numbers[0] + offset, y: numbers[1], isTurn: text.hasSuffix("!"))
    }
  }

  private static let outlines: [[CGPoint]] = written.map { letters in
    smooth(letters.flatMap { letter in letter.points.split(separator: " ").map { Point($0, offset: letter.x) } })
      .map { CGPoint(x: $0.x * 1.07 + $0.y * 0.27, y: -$0.y) }
  }

  /// A curve through the points: a centripetal Catmull–Rom spline, evened out between the turns.
  private static func smooth(_ points: [Point]) -> [Point] {
    var curve: [Point] = []
    func gap(_ a: Point, _ b: Point) -> CGFloat { max(0.001, hypot(a.x - b.x, a.y - b.y).squareRoot()) }
    for index in 0..<(points.count - 1) {
      let a = points[index], b = points[index + 1]
      let before = index == 0 || a.isTurn ? nil : points[index - 1]
      let after = index == points.count - 2 || b.isTurn ? nil : points[index + 2]
      let length = gap(a, b), lengthBefore = before.map { gap($0, a) }, lengthAfter = after.map { gap(b, $0) }
      func tangents(_ value: (Point) -> CGFloat) -> (CGFloat, CGFloat) {
        let step = value(b) - value(a)
        var first = step, last = step
        if let before, let lengthBefore {
          first = length * ((value(a) - value(before)) / lengthBefore - (value(b) - value(before)) / (lengthBefore + length) + step / length)
        }
        if let after, let lengthAfter {
          last = length * (step / length - (value(after) - value(a)) / (length + lengthAfter) + (value(after) - value(b)) / lengthAfter)
        }
        return (first, last)
      }
      let (x1, x2) = tangents(\.x), (y1, y2) = tangents(\.y)
      let steps = max(4, Int((hypot(b.x - a.x, b.y - a.y) / 14).rounded(.up)))
      for step in (index == 0 ? 0 : 1)...steps {
        let k = CGFloat(step) / CGFloat(steps), k2 = k * k, k3 = k2 * k
        let h1 = 2 * k3 - 3 * k2 + 1, h2 = k3 - 2 * k2 + k, h3 = 3 * k2 - 2 * k3, h4 = k3 - k2
        curve.append(
          Point(x: h1 * a.x + h2 * x1 + h3 * b.x + h4 * x2, y: h1 * a.y + h2 * y1 + h3 * b.y + h4 * y2, isTurn: step == steps && b.isTurn))
      }
    }
    for _ in 0..<26 {
      let last = curve
      for i in last.indices.dropFirst().dropLast() where !last[i].isTurn {
        curve[i].x = (last[i - 1].x + last[i].x * 2 + last[i + 1].x) / 4
        curve[i].y = (last[i - 1].y + last[i].y * 2 + last[i + 1].y) / 4
      }
    }
    return curve
  }
}
