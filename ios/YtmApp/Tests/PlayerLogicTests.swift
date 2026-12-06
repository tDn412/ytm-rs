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

if failures == 0 { print("Swift logic tests passed") } else { print("\(failures) failed"); exit(1) }
