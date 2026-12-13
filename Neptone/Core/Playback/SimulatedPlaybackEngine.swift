import Foundation

/// A `PlaybackEngine` that produces no audio and advances a clock through catalog durations.
///
/// The demo catalog has no media, so `-useMockData` runs on this engine and keeps the
/// pre-backend app's behaviour. Tests drive it with `advance(by:)` and `autoTick: false`.
@MainActor
final class SimulatedPlaybackEngine: PlaybackEngine {
    private(set) var status: PlaybackStatus = .idle
    private(set) var currentItem: PlaybackItem?
    private(set) var currentTime: TimeInterval = 0
    private(set) var rate: Float = 1
    private(set) var preparedNext: PlaybackItem?
    var eventHandler: (@MainActor (PlaybackEvent) -> Void)?

    private let autoTick: Bool
    private let tickInterval: Duration
    private var ticker: Task<Void, Never>?

    init(autoTick: Bool = true, tickInterval: Duration = .seconds(1)) {
        self.autoTick = autoTick
        self.tickInterval = tickInterval
    }

    func load(_ item: PlaybackItem, at time: TimeInterval, autoplay: Bool) {
        currentItem = item
        currentTime = clamp(time, for: item)
        preparedNext = nil
        emit(.time(item.ref, currentTime))
        autoplay ? play() : setStatus(.paused)
    }

    func prepareNext(_ item: PlaybackItem?) {
        preparedNext = item
    }

    func play() {
        guard currentItem != nil else { return }
        setStatus(.playing)
        startTicking()
    }

    func pause() {
        guard currentItem != nil else { return }
        ticker?.cancel()
        ticker = nil
        setStatus(.paused)
    }

    func seek(to time: TimeInterval) {
        guard let currentItem, time.isFinite else { return }
        currentTime = clamp(time, for: currentItem)
        emit(.time(currentItem.ref, currentTime))
    }

    func setRate(_ rate: Float) {
        self.rate = PlaybackRate.clamp(rate)
    }

    func stop() {
        ticker?.cancel()
        ticker = nil
        currentItem = nil
        preparedNext = nil
        currentTime = 0
        setStatus(.idle)
    }

    /// Moves the clock forward by wall-clock `interval`, scaled by the playback rate.
    func advance(by interval: TimeInterval) {
        guard status == .playing, let item = currentItem else { return }
        currentTime = min(currentTime + interval * Double(rate), item.duration)
        emit(.time(item.ref, currentTime))
        guard currentTime >= item.duration else { return }

        if let next = preparedNext {
            preparedNext = nil
            currentItem = next
            currentTime = 0
            emit(.advanced(from: item.ref, to: next.ref))
            emit(.time(next.ref, 0))
        } else {
            ticker?.cancel()
            ticker = nil
            setStatus(.paused)
            emit(.finished(item.ref))
        }
    }

    private func startTicking() {
        guard autoTick, ticker == nil else { return }
        let interval = tickInterval
        ticker = Task { [weak self] in
            let clock = ContinuousClock()
            var last = clock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { return }
                let now = clock.now
                let elapsed = (now - last).components
                last = now
                self?.advance(by: Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18)
            }
        }
    }

    private func clamp(_ time: TimeInterval, for item: PlaybackItem) -> TimeInterval {
        min(max(0, time), item.duration)
    }

    private func setStatus(_ newStatus: PlaybackStatus) {
        guard status != newStatus else { return }
        status = newStatus
        emit(.status(newStatus))
    }

    private func emit(_ event: PlaybackEvent) {
        eventHandler?(event)
    }
}
