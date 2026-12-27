import Foundation
import SnapClipCore
import Testing
@testable import SnapClipUI

@Suite("Preview interactions")
struct PreviewTests {
    @Test("Only saved screenshots switch from file to pixels with Option")
    func dragPayload() {
        #expect(PreviewDrag.payload(for: .image, hasFile: true, option: false) == .file)
        #expect(PreviewDrag.payload(for: .image, hasFile: true, option: true) == .image)
        #expect(PreviewDrag.payload(for: .image, hasFile: false, option: false) == .image)
        #expect(PreviewDrag.payload(for: .video(durationSeconds: 1), hasFile: true, option: true) == .file)
        #expect(PreviewDrag.payload(for: .video(durationSeconds: 1), hasFile: false, option: true) == .none)
        #expect(PreviewDrag.payload(for: .blocked, hasFile: true, option: false) == .none)
    }

    @MainActor
    @Test("Queued callbacks cannot dismiss a hovered or replacement card")
    func dismissal() {
        var events: [PreviewDismissal.Fire] = []
        var delays: [TimeInterval] = []
        let clock = PreviewDismissal { delay, action in
            delays.append(delay)
            events.append(action)
            return Timer(timeInterval: delay, repeats: false) { _ in }
        }
        var calls = 0
        clock.schedule(after: 4.5) { calls += 1 }
        clock.cancel()
        events[0]()
        clock.schedule(after: 2.5) { calls += 1 }
        clock.schedule(after: 4.5) { calls += 1 }
        events[1]()
        #expect(calls == 0)
        events[2]()
        events[2]()
        #expect(calls == 1)
        #expect(delays == [4.5, 2.5, 4.5])
    }
}
