import Foundation
import Network

/// The connection a session talks over: TCP to the camera (`NWByteStream`), a scripted camera in tests. Every callback
/// runs on the queue given to `start`.
public protocol RTSPByteStream: AnyObject, Sendable {
    /// Connects; `onReady` once connected, `onData` for each chunk received, `onClose(true)` when it failed before it was
    /// ready, `onClose(false)` when an open connection ended
    func start(queue: DispatchQueue, onReady: @escaping @Sendable () -> Void, onData: @escaping @Sendable (Data) -> Void, onClose: @escaping @Sendable (Bool) -> Void)
    /// Sends bytes (fire and forget)
    func send(_ data: Data)
    /// Closes the connection; no callback afterwards
    func cancel()
}

/// TCP to the camera's RTSP port (Network.framework: App Transport Security does not apply). `onClose(true)` when it
/// failed before it was ready.
public final class NWByteStream: RTSPByteStream, @unchecked Sendable {
    private let connection: NWConnection
    private var ready = false
    private var closed = false

    /// `connectTimeout` in seconds
    public init(host: String, port: UInt16, connectTimeout: Int = 5) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = connectTimeout
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? 554, using: NWParameters(tls: nil, tcp: tcp))
    }

    public func start(queue: DispatchQueue, onReady: @escaping @Sendable () -> Void, onData: @escaping @Sendable (Data) -> Void, onClose: @escaping @Sendable (Bool) -> Void) {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !closed else { return }
            switch state {
            case .ready:
                ready = true
                onReady()
                receive(onData: onData, onClose: onClose)
            case .failed, .waiting:
                closed = true
                connection.cancel()
                onClose(!ready)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func receive(onData: @escaping @Sendable (Data) -> Void, onClose: @escaping @Sendable (Bool) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !closed else { return }
            if let data, !data.isEmpty { onData(data) }
            if isComplete || error != nil {
                closed = true
                connection.cancel()
                onClose(false)
                return
            }
            receive(onData: onData, onClose: onClose)
        }
    }

    public func send(_ data: Data) {
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    public func cancel() {
        closed = true
        connection.cancel()
    }
}
