// Run from the repo root:
// swiftc ei-kana/KeyboardMonitor.swift Scripts/test_command_taps.swift -o /tmp/ei-kana-tap-tests
// /tmp/ei-kana-tap-tests
// Pure state tests: never opens a keyboard, requests permission, or changes input source.
import Foundation

@main
struct CommandTapTests {
    static func main() {
        typealias Key = CommandTapTracker.Key
        let left = Key(device: 1, page: 7, usage: 0xe3)
        let right = Key(device: 1, page: 7, usage: 0xe7)
        let letter = Key(device: 1, page: 7, usage: 0x06)
        let shift = Key(device: 1, page: 7, usage: 0xe1)
        let internalLetter = Key(device: 2, page: 7, usage: 0x06)
        let internalCommand = Key(device: 2, page: 7, usage: 0xe3)
        let volume = Key(device: 3, page: 0x0c, usage: 0xe9)
        var passed = 0
        func check(_ condition: Bool, _ name: String) {
            precondition(condition, name)
            passed += 1
        }
        for key in [left, right] {
            var state = CommandTapTracker()
            check(state.update(key, pressed: true, eligible: true) == nil, "no switch on press")
            check(state.update(key, pressed: false, eligible: true) == key.usage, "switch on lone release")
        }
        for other in [letter, shift, right, internalLetter, internalCommand, volume] {
            for releaseCommandFirst in [false, true] {
                var state = CommandTapTracker()
                _ = state.update(left, pressed: true, eligible: true)
                _ = state.update(other, pressed: true, eligible: other.page == 7)
                let first = releaseCommandFirst ? left : other
                let second = releaseCommandFirst ? other : left
                check(state.update(first, pressed: false, eligible: true) == nil, "chord first release")
                check(state.update(second, pressed: false, eligible: true) == nil, "chord final release")
            }
            var state = CommandTapTracker()
            _ = state.update(other, pressed: true, eligible: other.page == 7)
            _ = state.update(left, pressed: true, eligible: true)
            check(state.update(left, pressed: false, eligible: true) == nil, "key held before Command")
        }
        var state = CommandTapTracker()
        _ = state.update(internalCommand, pressed: true, eligible: true)
        check(state.update(internalCommand, pressed: false, eligible: true) == internalCommand.usage, "internal Command tap switches")
        _ = state.update(left, pressed: true, eligible: false)
        check(state.update(left, pressed: false, eligible: true) == nil, "disabled press ignored")
        _ = state.update(left, pressed: true, eligible: true)
        _ = state.update(left, pressed: true, eligible: true)
        check(state.update(left, pressed: false, eligible: true) == left.usage, "duplicate press does not add a tap")
        check(state.update(left, pressed: false, eligible: true) == nil, "duplicate release ignored")
        _ = state.update(left, pressed: true, eligible: true)
        state.removeDevice(1)
        check(state.update(left, pressed: false, eligible: true) == nil, "disconnect cancels tap")
        _ = state.update(left, pressed: true, eligible: true)
        state.cancel()
        check(state.update(left, pressed: false, eligible: true) == nil, "cancel prevents tap")
        _ = state.update(left, pressed: true, eligible: true)
        state.reset()
        check(state.update(left, pressed: false, eligible: true) == nil, "reset prevents tap")
        state.seedHeld(internalLetter)
        _ = state.update(left, pressed: true, eligible: true)
        check(state.update(left, pressed: false, eligible: true) == nil, "startup held key blocks tap")
        _ = state.update(internalLetter, pressed: false, eligible: false)
        _ = state.update(right, pressed: true, eligible: true)
        check(state.update(right, pressed: false, eligible: true) == right.usage, "recovers after chord/startup state")
        var shortcut = CommandTapTracker()
        _ = shortcut.update(left, pressed: true, eligible: true)
        _ = shortcut.update(letter, pressed: true, eligible: true)
        _ = shortcut.update(letter, pressed: false, eligible: true)
        check(shortcut.update(left, pressed: false, eligible: true) == nil, "shortcut does not switch")
        check(shortcut.completedDrop?.reason == .chord, "shortcut is recorded as chord, not heldNotEmpty")

        var missedRelease = CommandTapTracker()
        _ = missedRelease.update(letter, pressed: true, eligible: true)
        _ = missedRelease.update(left, pressed: true, eligible: true)
        check(missedRelease.update(left, pressed: false, eligible: true) == nil, "missed release initially blocks tap")
        check(missedRelease.completedDrop?.reason == .heldNotEmpty, "blocked tap records held-key reason")
        check(missedRelease.completedDrop?.heldCount == 1, "blocked tap records held-key count")
        check(missedRelease.pruneHeld { _ in false } == 1, "prune removes released key")
        check(missedRelease.heldCount == 0, "no stale held key remains")
        _ = missedRelease.update(left, pressed: true, eligible: true)
        check(missedRelease.update(left, pressed: false, eligible: true) == left.usage, "tap recovers after pruning")

        state.seedHeld(internalLetter)
        state.seedHeld(letter)
        check(state.pruneHeld { $0 == internalLetter } == 1, "only released key pruned")
        check(state.heldCount == 1, "physical key retained across keyboards")
        _ = state.update(right, pressed: true, eligible: true)
        check(state.update(right, pressed: false, eligible: true) == nil, "physical key still blocks tap")
        _ = state.update(internalLetter, pressed: false, eligible: true)

        _ = state.update(left, pressed: true, eligible: true)
        state.cancel(with: .init(reason: .mouseButton))
        check(state.update(left, pressed: false, eligible: true) == nil, "mouse down cancels tap after button is released")
        check(state.completedDrop?.reason == .mouseButton, "mouse drop reason survives until Command release")
        _ = state.update(left, pressed: false, eligible: true)
        check(state.completedDrop == nil, "duplicate release does not repeat drop")

        print("Passed \(passed) Command-tap regression assertions")
    }
}
