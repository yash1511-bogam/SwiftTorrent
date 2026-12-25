import Foundation

/// Divides a speed limit between transfers by priority weight.
///
/// Water-filling keeps it work-conserving: a transfer that can't use its full share (few
/// peers, nearly finished) keeps only what it uses, and the remainder is redistributed to the
/// others by weight, so a limit is never left partly unused.
enum BandwidthAllocator {
  struct Claim {
    var weight: Double
    /// Bytes per second the transfer could use (`.infinity` when it's limited by its share).
    var demand: Double
  }

  static func allocate(limit: Double, claims: [Claim]) -> [Double] {
    var allocation = Array(repeating: 0.0, count: claims.count)
    var active = Set(claims.indices.filter { claims[$0].weight > 0 })
    var remaining = max(limit, 0)
    while !active.isEmpty {
      let totalWeight = active.reduce(0) { $0 + claims[$1].weight }
      let satisfied = active.filter { claims[$0].demand <= remaining * claims[$0].weight / totalWeight }
      if satisfied.isEmpty {
        for index in active { allocation[index] = remaining * claims[index].weight / totalWeight }
        break
      }
      for index in satisfied {
        allocation[index] = claims[index].demand
        remaining -= claims[index].demand
        active.remove(index)
      }
    }
    return allocation
  }
}
