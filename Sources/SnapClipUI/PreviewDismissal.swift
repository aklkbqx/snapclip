import Foundation

/// A queued timer callback must never close a replacement card.
@MainActor
final class PreviewDismissal {
    typealias Fire = @MainActor @Sendable () -> Void
    private let scheduleTimer: (TimeInterval, @escaping Fire) -> Timer
    private var timer: Timer?

    init(scheduleTimer: @escaping (TimeInterval, @escaping Fire) -> Timer = { seconds, fire in
        Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in
            Task { @MainActor in fire() }
        }
    }) {
        self.scheduleTimer = scheduleTimer
    }

    private var generation = 0

    func cancel() {
        generation &+= 1
        timer?.invalidate()
        timer = nil
    }

    func schedule(after seconds: TimeInterval, action: @escaping @MainActor @Sendable () -> Void) {
        cancel()
        let token = generation
        timer = scheduleTimer(seconds) { [weak self] in
            guard let self, self.generation == token else { return }
            self.cancel()
            action()
        }
    }
}
