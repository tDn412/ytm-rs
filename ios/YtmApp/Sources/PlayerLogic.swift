import Foundation

/// Pure logic of the player and lyrics, kept free of UI and Rust so it can be tested.
enum PlayerLogic {
    enum RepeatMode: CaseIterable {
        case off, one, all

        var next: RepeatMode {
            switch self {
            case .off: return .one
            case .one: return .all
            case .all: return .off
            }
        }
    }

    /// Bounded recovery attempts. A new user play request gets a fresh budget.
    static func retryDelay(after attempts: Int, isLocal: Bool) -> Double? {
        guard !isLocal, (0..<3).contains(attempts) else { return nil }
        return [1.0, 2.0, 4.0][attempts]
    }

    /// A pause or route loss during a call permanently cancels its auto-resume.
    struct Interruption {
        private(set) var isActive = false
        private var resumeWhenPermitted = false

        mutating func begin(wasPlaying: Bool) {
            guard !isActive else { return }
            isActive = true
            resumeWhenPermitted = wasPlaying
        }

        mutating func cancelAutomaticResume() {
            resumeWhenPermitted = false
        }

        mutating func end(systemAllowsResume: Bool) -> Bool {
            let resume = isActive && resumeWhenPermitted && systemAllowsResume
            isActive = false
            resumeWhenPermitted = false
            return resume
        }
    }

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
    static func nextIndex(after index: Int, count: Int, repeatMode: RepeatMode = .off,
                          naturalEnd: Bool = false) -> Int? {
        guard count > 0, (0..<count).contains(index) else { return nil }
        if naturalEnd && repeatMode == .one { return index }
        if index + 1 < count { return index + 1 }
        return repeatMode == .all ? 0 : nil
    }
}
