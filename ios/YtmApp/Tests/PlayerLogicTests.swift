import Foundation

struct Item: Identifiable, Equatable { let id: Int }

var failures = 0
func check(_ cond: Bool, _ msg: String) {
    if !cond { print("FAIL: \(msg)"); failures += 1 }
}

// shuffled: starts with `first`, keeps every item once, for many random runs.
let items = (1...50).map(Item.init)
var differsFromOrder = false
for _ in 0..<200 {
    let first = items.randomElement()!
    let out = PlayerLogic.shuffled(items, first: first)
    check(out.first == first, "first item stays first")
    check(out.count == items.count, "same length")
    check(Set(out.map(\.id)) == Set(items.map(\.id)), "same items, none repeated")
    if out.map(\.id) != items.map(\.id) { differsFromOrder = true }
}
check(differsFromOrder, "shuffle actually reorders")
check(PlayerLogic.shuffled([Item(id: 1)], first: Item(id: 1)) == [Item(id: 1)], "single item")

// activeIndex
let starts: [UInt64?] = [1000, 5000, nil, 9000]
check(PlayerLogic.activeIndex(starts: starts, synced: true, nowMs: 0) == nil, "before first line")
check(PlayerLogic.activeIndex(starts: starts, synced: true, nowMs: 1000) == 0, "at first line")
check(PlayerLogic.activeIndex(starts: starts, synced: true, nowMs: 4999) == 0, "just before second")
check(PlayerLogic.activeIndex(starts: starts, synced: true, nowMs: 5000) == 1, "at second line")
check(PlayerLogic.activeIndex(starts: starts, synced: true, nowMs: 8999) == 1, "untimed line skipped")
check(PlayerLogic.activeIndex(starts: starts, synced: true, nowMs: 9000) == 3, "at last line")
check(PlayerLogic.activeIndex(starts: starts, synced: true, nowMs: 999_999) == 3, "after the end")
check(PlayerLogic.activeIndex(starts: starts, synced: false, nowMs: 5000) == nil, "unsynced lyrics")
check(PlayerLogic.activeIndex(starts: [], synced: true, nowMs: 5000) == nil, "no lines")

// nextIndex
check(PlayerLogic.nextIndex(after: 0, count: 3) == 1, "next in middle")
check(PlayerLogic.nextIndex(after: 2, count: 3) == nil, "end of queue")
check(PlayerLogic.nextIndex(after: 0, count: 0) == nil, "empty queue")

// Queue completion differs from an explicit skip while repeat-one is enabled.
check(PlayerLogic.nextIndex(after: 1, count: 3, repeatMode: .one, naturalEnd: true) == 1, "repeat current on natural end")
check(PlayerLogic.nextIndex(after: 1, count: 3, repeatMode: .one) == 2, "manual next escapes repeat one")
check(PlayerLogic.nextIndex(after: 2, count: 3, repeatMode: .all, naturalEnd: true) == 0, "repeat all wraps")
check(PlayerLogic.nextIndex(after: 0, count: 1, repeatMode: .all, naturalEnd: true) == 0, "repeat single queue")
check(PlayerLogic.nextIndex(after: -1, count: 3) == nil, "reject invalid index")
check(PlayerLogic.nextIndex(after: 0, count: 0, repeatMode: .all) == nil, "repeat empty queue")
check(PlayerLogic.RepeatMode.off.next == .one && PlayerLogic.RepeatMode.one.next == .all && PlayerLogic.RepeatMode.all.next == .off, "repeat cycle")
check(PlayerLogic.retryDelay(after: 0, isLocal: false) == 1, "first retry delay")
check(PlayerLogic.retryDelay(after: 1, isLocal: false) == 2, "second retry delay")
check(PlayerLogic.retryDelay(after: 2, isLocal: false) == 4, "third retry delay")
check(PlayerLogic.retryDelay(after: 3, isLocal: false) == nil, "stop after three retries")
check(PlayerLogic.retryDelay(after: 0, isLocal: true) == nil, "no network retries for local file")
var interruption = PlayerLogic.Interruption()
interruption.begin(wasPlaying: true)
check(interruption.end(systemAllowsResume: true), "resume active playback after permitted interruption")
check(!interruption.end(systemAllowsResume: true), "ignore duplicate interruption end")
interruption.begin(wasPlaying: false)
check(!interruption.end(systemAllowsResume: true), "never start previously paused music")
interruption.begin(wasPlaying: true)
check(!interruption.end(systemAllowsResume: false), "respect system denial")
interruption.begin(wasPlaying: true)
interruption.cancelAutomaticResume()
check(!interruption.end(systemAllowsResume: true), "pause or unplug during call cancels resume")

if failures == 0 { print("Swift logic tests passed") } else { print("\(failures) failed"); exit(1) }
