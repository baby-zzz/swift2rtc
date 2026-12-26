import Foundation

/// Why a camera's speaker cannot be used
public enum BackchannelError: Error, Equatable, Sendable {
    /// No answer, the connection broke, or the address is not one that may be connected to
    case unreachable
    /// The camera refused the login
    case unauthorized
    /// The camera has no speaker this library can send to
    case unsupported
    /// Another client has the speaker
    case busy
    /// Any other refusal, with the camera's status when it gave one
    case failed(status: Int? = nil)
}

/// An open way to a camera's speaker: G.711 payloads go in, the link converts and frames them as the camera wants them.
/// `send` and `close` may be called from any thread.
public protocol BackchannelLink: AnyObject, Sendable {
    /// Sends one payload (8 kHz mono; 20 ms, 160 bytes, is the usual block). Throws `BackchannelError.unreachable` once the
    /// link is closed.
    func send(_ payload: Data, as law: G711Law) throws
    /// Ends the talk; `onClosed` is not called for it
    func close()
    /// `handler` is called once, on any thread, when the camera or the network ended the link (at once if that happened
    /// already)
    func onClosed(_ handler: @escaping @Sendable () -> Void)
}

/// What every link keeps about its end: closed here or dropped, and who is told
package final class LinkLifetime: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false
    private var dropped = false
    private var handler: (@Sendable () -> Void)?

    package init() {}

    package var isOpen: Bool { lock.withLock { !closed && !dropped } }

    /// True the first time the link is closed from this side
    package func close() -> Bool {
        lock.withLock {
            guard !closed else { return false }
            closed = true
            handler = nil
            return true
        }
    }

    /// The other side ended it
    package func drop() {
        let report: (@Sendable () -> Void)? = lock.withLock {
            guard !closed, !dropped else { return nil }
            dropped = true
            defer { handler = nil }
            return handler
        }
        report?()
    }

    package func onClosed(_ new: @escaping @Sendable () -> Void) {
        let now: Bool = lock.withLock {
            if closed { return false }
            if dropped { return true }
            handler = new
            return false
        }
        if now { new() }
    }
}
