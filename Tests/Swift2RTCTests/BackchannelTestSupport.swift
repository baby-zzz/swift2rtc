import CryptoKit
import Foundation
import Network
@testable import Swift2RTCCore

/// A scripted device behind `RTSPByteStream`: records what the client sends and answers through `onSend`
final class FakeDeviceStream: RTSPByteStream, @unchecked Sendable {
    private let lock = NSLock()
    private var queue: DispatchQueue?
    private var onData: (@Sendable (Data) -> Void)?
    private var onClose: (@Sendable (Bool) -> Void)?
    private var _sent = Data()
    private var _cancelled = false
    private let refuses: Bool
    private let silent: Bool
    var onSend: (@Sendable (Data, FakeDeviceStream) -> Void)?

    init(refuses: Bool = false, silent: Bool = false, onSend: (@Sendable (Data, FakeDeviceStream) -> Void)? = nil) {
        self.refuses = refuses
        self.silent = silent
        self.onSend = onSend
    }

    var sent: Data { lock.withLock { _sent } }
    var sentText: String { String(decoding: sent, as: UTF8.self) }
    var cancelled: Bool { lock.withLock { _cancelled } }

    func start(queue: DispatchQueue, onReady: @escaping @Sendable () -> Void, onData: @escaping @Sendable (Data) -> Void, onClose: @escaping @Sendable (Bool) -> Void) {
        lock.withLock {
            self.queue = queue
            self.onData = onData
            self.onClose = onClose
        }
        if silent { return }
        queue.async { [refuses] in refuses ? onClose(true) : onReady() }
    }

    func send(_ data: Data) {
        lock.withLock { _sent.append(data) }
        onSend?(data, self)
    }

    func cancel() { lock.withLock { _cancelled = true } }

    func reply(_ data: Data) {
        let (queue, onData) = lock.withLock { (self.queue, self.onData) }
        queue?.async { onData?(data) }
    }

    func reply(_ text: String) { reply(Data(text.utf8)) }

    /// The device closes the connection
    func drop() {
        let (queue, onClose) = lock.withLock { (self.queue, self.onClose) }
        queue?.async { onClose?(false) }
    }
}

/// Counts calls from any thread
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0
    var count: Int { lock.withLock { _count } }
    func set() { lock.withLock { _count += 1 } }
}

func sha256Hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
