import CoreAudio
import Testing
@testable import MaestroApp

/// 2026-12-20: after a ThunderBridge→USB switch Maestro USB appeared about
/// 5 s after the unit, the 3 s wait fell back to USB Audio, and the output
/// stayed there.
@MainActor
struct USBOutputAutoSwitchTests {
    final class World {
        var polls = 0
        var maestroAfterPolls: Int?
        var current: AudioDeviceID = 1
        var sets: [AudioDeviceID] = []
        var userPicksAtPoll: Int?
    }
    static let maestro: AudioDeviceID = 50, usbAudio: AudioDeviceID = 40, speakers: AudioDeviceID = 9

    func autoSwitch(_ w: World) -> USBOutputAutoSwitch {
        USBOutputAutoSwitch(
            maestroUSB: { w.maestroAfterPolls.map { w.polls >= $0 } == true ? Self.maestro : nil },
            classCompliantUSB: { Self.usbAudio },
            currentDefault: { w.current },
            setDefault: { w.current = $0; w.sets.append($0); return true },
            sleep: { _ in
                w.polls += 1
                if w.polls == w.userPicksAtPoll { w.current = Self.speakers }
            })
    }

    @Test func maestroUSBThatAppearsAfterTheFallbackTakesOver() async {
        let w = World()
        w.maestroAfterPolls = 20   // 5 s
        let final = await autoSwitch(w).run()
        #expect(w.sets == [Self.usbAudio, Self.maestro])
        #expect(final == Self.maestro)
    }

    @Test func maestroUSBInTimeIsUsedDirectly() async {
        let w = World()
        w.maestroAfterPolls = 4
        await autoSwitch(w).run()
        #expect(w.sets == [Self.maestro])
    }

    @Test func anOutputChosenAfterTheFallbackIsLeftAlone() async {
        let w = World()
        w.maestroAfterPolls = 30
        w.userPicksAtPoll = 16
        await autoSwitch(w).run()
        #expect(w.sets == [Self.usbAudio])
        #expect(w.current == Self.speakers)
    }

    @Test func withoutMaestroUSBTheOutputStaysOnUSBAudioAndTheWaitEnds() async {
        let w = World()
        let final = await autoSwitch(w).run()
        #expect(w.sets == [Self.usbAudio])
        #expect(final == Self.usbAudio)
        #expect(w.polls == USBOutputAutoSwitch.firstPolls + USBOutputAutoSwitch.followUpPolls)
    }
}
