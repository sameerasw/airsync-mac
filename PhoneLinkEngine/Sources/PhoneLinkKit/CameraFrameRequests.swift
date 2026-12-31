/// The extension's source clock drives reads from the app. A reply can arrive after either stream
/// has stopped and restarted, even with the same client.
final class CameraFrameRequests<Sender> {
    private(set) var readers = 0
    var sender: Sender? {
        didSet { pending = nil }
    }
    private var nextID: UInt64 = 0
    private var pending: UInt64?

    /// The first reader starts the frame clock.
    func startReading() -> Bool {
        readers += 1
        return readers == 1
    }

    /// The last reader stops the clock and discards any outstanding reply.
    func stopReading() -> Bool {
        guard readers > 0 else { return false }
        readers -= 1
        guard readers == 0 else { return false }
        pending = nil
        return true
    }

    /// Called only by the source timer. Skip a tick if the previous request is still in flight.
    func tick() -> (sender: Sender, id: UInt64)? {
        guard readers > 0, let sender, pending == nil else { return nil }
        nextID += 1
        pending = nextID
        return (sender, nextID)
    }

    /// A completion, including an empty queue or an error, never starts another read.
    func finish(_ id: UInt64) -> Bool {
        guard pending == id else { return false }
        pending = nil
        return true
    }
}
