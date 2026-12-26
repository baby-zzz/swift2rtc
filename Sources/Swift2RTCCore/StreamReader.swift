import Foundation

/// Request and answer over an `RTSPByteStream` for the clients that send audio to a camera: connect, write, and wait (with a
/// timeout) until the bytes received so far hold what is wanted; afterwards `monitor` hands over everything that arrives and
/// the end of the connection. One wait at a time. All state lives on the reader's queue.
package final class StreamReader: @unchecked Sendable {
    package enum Failure: Error, Equatable {
        /// It never connected
        case unreachable
        /// The connection ended (or was closed here)
        case closed
        case timeout
    }

    private struct Waiter {
        var attempt: () -> Bool
        var fail: (any Error) -> Void
    }

    private let stream: any RTSPByteStream
    private let queue = DispatchQueue(label: "swift2rtc.reader")
    private var buffer = Data()
    private var ended = false
    private var waiter: Waiter?
    private var generation = 0
    private var dataHandler: ((Data) -> Void)?
    private var endHandler: (() -> Void)?

    package init(stream: any RTSPByteStream) {
        self.stream = stream
    }

    package func connect(timeout: TimeInterval) async throws {
        try await wait(timeout: timeout, take: { _ in nil }, begin: { [self] resume in
            stream.start(queue: queue, onReady: { resume(()) }, onData: { [weak self] data in
                self?.received(data)
            }, onClose: { [weak self] beforeReady in
                self?.finish(beforeReady ? .unreachable : .closed)
            })
        })
    }

    /// Waits until `take` returns a value from the bytes received (it removes what it used)
    package func wait<Value: Sendable>(timeout: TimeInterval, take: @escaping @Sendable (inout Data) throws -> Value?) async throws -> Value {
        try await wait(timeout: timeout, take: take, begin: nil)
    }

    private func wait<Value: Sendable>(timeout: TimeInterval, take: @escaping @Sendable (inout Data) throws -> Value?,
                                       begin: (@Sendable (_ resume: @escaping @Sendable (Value) -> Void) -> Void)?) async throws -> Value {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Value, any Error>) in
            queue.async { [self] in
                generation += 1
                let mine = generation
                waiter = Waiter(attempt: { [self] in
                    do {
                        guard let value = try take(&buffer) else { return false }
                        continuation.resume(returning: value)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                    return true
                }, fail: { continuation.resume(throwing: $0) })
                queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                    guard let self, generation == mine else { return }
                    failWaiter(Failure.timeout)
                }
                if let begin {
                    // Connecting: resumed by the stream's `onReady`, not by bytes
                    begin { [weak self] value in
                        guard let self, generation == mine, waiter != nil else { return }
                        waiter = nil
                        continuation.resume(returning: value)
                    }
                } else {
                    attempt()
                    if ended { failWaiter(Failure.closed) }
                }
            }
        }
    }

    /// The bytes before `marker`, which is consumed with them; throws `Failure.closed` past `limit` bytes without it
    package func read(until marker: Data, limit: Int, timeout: TimeInterval) async throws -> Data {
        try await wait(timeout: timeout) { buffer in
            guard let found = buffer.range(of: marker) else {
                if buffer.count > limit { throw Failure.closed }
                return nil
            }
            let before = Data(buffer[buffer.startIndex..<found.lowerBound])
            buffer = Data(buffer[found.upperBound...])
            return before
        }
    }

    /// The next `count` bytes
    package func read(count: Int, timeout: TimeInterval) async throws -> Data {
        try await wait(timeout: timeout) { buffer in
            guard buffer.count >= count else { return nil }
            let taken = Data(buffer.prefix(count))
            buffer = Data(buffer.dropFirst(count))
            return taken
        }
    }

    /// From now on every byte goes to `data` (what is buffered first); `end` is called once when the other side ends the
    /// connection, at once when it already did. Neither after `close`.
    package func monitor(data: @escaping @Sendable (Data) -> Void, end: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            dataHandler = data
            endHandler = end
            if !buffer.isEmpty {
                let pending = buffer
                buffer = Data()
                data(pending)
            }
            if ended { reportEnd() }
        }
    }

    package func send(_ data: Data) {
        stream.send(data)
    }

    /// Closes the connection, after `delay` seconds for a last request to leave; no handler is called afterwards
    package func close(after delay: TimeInterval = 0) {
        queue.async { [self] in
            ended = true
            dataHandler = nil
            endHandler = nil
            failWaiter(Failure.closed)
            let stream = stream
            if delay > 0 { queue.asyncAfter(deadline: .now() + delay) { stream.cancel() } } else { stream.cancel() }
        }
    }

    private func received(_ data: Data) {
        guard !ended else { return }
        if let dataHandler { return dataHandler(data) }
        buffer.append(data)
        attempt()
    }

    private func attempt() {
        guard let current = waiter else { return }
        waiter = nil
        if !current.attempt() { waiter = current }
    }

    private func finish(_ failure: Failure) {
        guard !ended else { return }
        ended = true
        failWaiter(failure)
        reportEnd()
    }

    private func failWaiter(_ error: any Error) {
        let current = waiter
        waiter = nil
        current?.fail(error)
    }

    private func reportEnd() {
        let handler = endHandler
        endHandler = nil
        dataHandler = nil
        handler?()
    }
}
