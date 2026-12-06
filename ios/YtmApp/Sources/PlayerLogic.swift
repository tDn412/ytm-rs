import Foundation

/// Pure logic of the player and lyrics, kept free of UI and Rust so it can be tested.
enum PlayerLogic {
    /// `list` in random order with `first` at the front, and every item exactly once.
    static func shuffled<T: Identifiable>(_ list: [T], first: T) -> [T] where T.ID: Hashable {
        [first] + list.filter { $0.id != first.id }.shuffled()
    }

    /// The line being sung: the last one that has started by `nowMs`. Nil for lyrics
    /// without timing, or before the first line.
    static func activeIndex(starts: [UInt64?], synced: Bool, nowMs: UInt64) -> Int? {
        guard synced else { return nil }
        var found: Int?
        for (i, start) in starts.enumerated() {
            guard let start else { continue }
            if start <= nowMs { found = i } else { break }
        }
        return found
    }

    /// The index to play after `index`, or nil at the end of the queue.
    static func nextIndex(after index: Int, count: Int) -> Int? {
        index + 1 < count ? index + 1 : nil
    }
}
