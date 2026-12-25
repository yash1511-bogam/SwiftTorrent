import Foundation

/// A token bucket that throttles transfers to a byte rate.
///
/// Callers take tokens before moving data. When the bucket is in debt, the caller sleeps
/// until the debt is repaid, which spreads traffic evenly without busy-waiting.
public actor TokenBucket {
  public private(set) var rate: Int?
  private var tokens: Double
  private var lastRefill: ContinuousClock.Instant
  private let clock = ContinuousClock()

  /// - Parameter rate: Bytes per second, or nil for unlimited.
  public init(rate: Int?) {
    self.rate = rate
    tokens = Double(rate ?? 0)
    lastRefill = clock.now
  }

  public func setRate(_ newRate: Int?) {
    refill()
    rate = newRate.flatMap { $0 > 0 ? $0 : nil }
    tokens = min(tokens, capacity)
  }

  private var capacity: Double {
    guard let rate else { return .infinity }
    // Allow up to half a second of burst, but at least a few blocks.
    return max(Double(rate) / 2, Double(4 * PiecePicker.blockSize))
  }

  private func refill() {
    let now = clock.now
    let elapsed = now - lastRefill
    lastRefill = now
    guard let rate else { return }
    let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    tokens = min(capacity, tokens + seconds * Double(rate))
  }

  /// Takes `bytes` tokens, sleeping if the bucket is over its rate.
  public func acquire(_ bytes: Int) async {
    guard let rate else { return }
    refill()
    tokens -= Double(bytes)
    if tokens < 0 {
      let wait = -tokens / Double(rate)
      try? await Task.sleep(for: .milliseconds(Int(wait * 1000)))
    }
  }

  /// Takes tokens only if they are available right now.
  public func tryAcquire(_ bytes: Int) -> Bool {
    guard rate != nil else { return true }
    refill()
    guard tokens >= Double(bytes) else { return false }
    tokens -= Double(bytes)
    return true
  }
}

/// Measures a transfer rate over a short sliding window.
public struct SpeedMeter: Sendable {
  private static let window = 5
  private var buckets = Array(repeating: Int64(0), count: SpeedMeter.window + 1)
  private var bucketSecond: Int = -1
  private var started: TimeInterval = -1
  public private(set) var total: Int64 = 0

  public init() {}

  public static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

  public mutating func record(_ bytes: Int, at time: TimeInterval = SpeedMeter.now) {
    advance(to: time)
    buckets[bucketSecond % buckets.count] += Int64(bytes)
    total += Int64(bytes)
  }

  private mutating func advance(to time: TimeInterval) {
    let second = Int(time)
    if started < 0 { started = time }
    if bucketSecond < 0 { bucketSecond = second }
    if second - bucketSecond >= buckets.count {
      for i in buckets.indices { buckets[i] = 0 }
    } else {
      var s = bucketSecond + 1
      while s <= second {
        buckets[s % buckets.count] = 0
        s += 1
      }
    }
    bucketSecond = max(bucketSecond, second)
  }

  /// Bytes per second averaged over the last few seconds.
  public mutating func rate(at time: TimeInterval = SpeedMeter.now) -> Double {
    advance(to: time)
    let sum = buckets.reduce(0, +) - buckets[bucketSecond % buckets.count]
    let span = min(Double(Self.window), max(time.rounded(.down) - started.rounded(.down), 1))
    // Include the current partial second proportionally.
    let fraction = time - time.rounded(.down)
    let current = Double(buckets[bucketSecond % buckets.count])
    return (Double(sum) + current) / (span + fraction)
  }
}
