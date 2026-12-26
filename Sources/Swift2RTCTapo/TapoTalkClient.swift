import Foundation
@_exported import Swift2RTCCore

/// An open talk and the hash of the password the camera accepted (`md5` after a key without `md5Preferred`: set it, so the
/// next open costs no refused attempt)
public struct TapoTalk: Sendable {
    public var link: any BackchannelLink
    public var hash: TapoHash

    public init(link: any BackchannelLink, hash: TapoHash) {
        self.link = link
        self.hash = hash
    }
}

/// TP-Link Tapo's own two-way audio (Tapo cameras offer no ONVIF backchannel), after go2rtc's pkg/tapo and pytapo (MIT): on
/// port 8800, `POST /stream` (multipart/mixed) answered with a Digest challenge, the same request again on the same
/// connection with the login (user `admin`, the TP-Link password's hash), then the talk request as a JSON part, whose answer
/// names the session; then PAT and PMT and one MPEG-TS part per 40 ms of G.711 A-law. Closing the connection ends the talk.
///
/// One login attempt per `open`: SHA-256 when the challenge says `encrypt_type="3"`, and after its 401 one MD5 retry on a
/// new connection; never more (Tapo locks the account after a few failures). A non-zero `error_code`, or a connection closed
/// right after the talk request: the speaker is taken (`BackchannelError.busy`).
public struct TapoTalkClient: Sendable {
    public static let port: UInt16 = 8800
    /// 40 ms of 8 kHz A-law: one part
    static let samplesPerPart = 320
    static let boundaryName = "--client-stream-boundary--"
    static let talkRequest = "{\"params\":{\"talk\":{\"mode\":\"aec\"},\"method\":\"get\"},\"seq\":3,\"type\":\"request\"}"

    private let host: String
    private let port: UInt16
    private let connectTimeout: TimeInterval
    private let readTimeout: TimeInterval
    private let allows: @Sendable (InetAddress) -> Bool
    private let logger: any Swift2RTCLogger
    private let makeStream: @Sendable (String, UInt16) -> any RTSPByteStream

    /// - Parameters:
    ///   - host: the camera's IP address (no names: what `allows` checks is what is connected to)
    ///   - allows: which addresses may be connected to (by default private ones)
    ///   - connect: opens the byte stream (TCP; a scripted camera in tests)
    public init(host: String, port: UInt16 = TapoTalkClient.port, connectTimeout: TimeInterval = 3, readTimeout: TimeInterval = 5,
                allows: @escaping @Sendable (InetAddress) -> Bool = { $0.isPrivate }, logger: any Swift2RTCLogger = NoopLogger(),
                connect: @escaping @Sendable (String, UInt16) -> any RTSPByteStream = { NWByteStream(host: $0, port: $1) }) {
        self.host = host
        self.port = port
        self.connectTimeout = connectTimeout
        self.readTimeout = readTimeout
        self.allows = allows
        self.logger = logger
        makeStream = connect
    }

    /// The talk port takes a connection (the cheap check before offering to talk); nothing is sent
    public func isReachable() async -> Bool {
        do {
            try await connect().close()
            return true
        } catch {
            return false
        }
    }

    /// Logs in with `key` and asks to talk
    public func open(_ key: TapoKey) async throws(BackchannelError) -> TapoTalk {
        let login = try await login(key, forced: nil)
        do {
            let session = try await talk(login)
            let link = TapoTalkLink(reader: login.reader, sessionId: session)
            logger.log(.info, "Tapo talk open (\(login.hash))")
            return TapoTalk(link: link, hash: login.hash)
        } catch {
            login.reader.close()
            throw error
        }
    }

    private struct Login {
        var reader: StreamReader
        var hash: TapoHash
        var cipher: TapoCipher?
    }

    private func connect() async throws(BackchannelError) -> StreamReader {
        guard let address = InetAddress(host), allows(address) else { throw .unreachable }
        let reader = StreamReader(stream: makeStream(address.hostWithScope, port))
        do {
            try await reader.connect(timeout: connectTimeout)
        } catch {
            reader.close()
            throw .unreachable
        }
        return reader
    }

    private func login(_ key: TapoKey, forced: TapoHash?) async throws(BackchannelError) -> Login {
        let reader = try await connect()
        do {
            let first = try await exchange(reader, authorization: nil)
            guard first.status == 401 else { throw BackchannelError.failed(status: first.status) }
            guard let challenge = TapoDigest.challenge(first.headers["www-authenticate"]) else { throw BackchannelError.failed(status: 401) }
            let hash = forced ?? TapoDigest.firstHash(challenge, key)
            let hashed = key.hashed(hash)
            let answer = try await exchange(reader, authorization: TapoDigest.authorization(challenge, hashed: hashed, cnonce: HTTPDigest.cnonce()))
            if answer.status == 200 {
                return Login(reader: reader, hash: hash, cipher: TapoCipher(keyExchange: answer.headers["key-exchange"], hashed: hashed))
            }
            guard answer.status == 401 else { throw BackchannelError.failed(status: answer.status) }
            // One MD5 retry, on a new connection with a new challenge, only after SHA-256 was refused
            guard hash == .sha256, forced == nil else { throw BackchannelError.unauthorized }
            reader.close()
            return try await login(key, forced: .md5)
        } catch let error as BackchannelError {
            reader.close()
            throw error
        } catch {
            reader.close()
            throw .unreachable
        }
    }

    private struct Head {
        var status: Int
        var headers: [String: String]
    }

    private func exchange(_ reader: StreamReader, authorization: String?) async throws -> Head {
        let hostHeader = host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
        // go2rtc's request, header for header (what the cameras answer)
        var lines = [
            "POST \(TapoDigest.uri) HTTP/1.1",
            "Host: \(hostHeader)",
            "User-Agent: Go-http-client/1.1",
            "Content-Length: 0",
            "Content-Type: multipart/mixed; boundary=\(Self.boundaryName)",
        ]
        if let authorization { lines.append("Authorization: \(authorization)") }
        reader.send(Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8))
        let head = String(decoding: try await reader.read(until: Self.headEnd, limit: 16 * 1024, timeout: readTimeout), as: UTF8.self)
        var text = head.components(separatedBy: "\r\n")
        let statusLine = text.removeFirst().split(separator: " ")
        guard statusLine.count >= 2, let status = Int(statusLine[1]) else { throw BackchannelError.failed() }
        let headers = Self.headers(text)
        if let length = headers["content-length"].flatMap(Int.init), length > 0 {
            guard length <= Self.maxPart else { throw BackchannelError.failed(status: status) }
            _ = try await reader.read(count: length, timeout: readTimeout)
        }
        return Head(status: status, headers: headers)
    }

    /// The talk request; the session id of its answer
    private func talk(_ login: Login) async throws(BackchannelError) -> String {
        login.reader.send(Self.part("application/json", Data(Self.talkRequest.utf8), extra: "", trailingCRLF: true))
        let body: Data
        do {
            _ = try await login.reader.read(until: Data("--device-stream-boundary--".utf8), limit: 256 * 1024, timeout: readTimeout)
            let headers = Self.headers(String(decoding: try await login.reader.read(until: Self.headEnd, limit: 16 * 1024, timeout: readTimeout), as: UTF8.self)
                .components(separatedBy: "\r\n"))
            let length = headers["content-length"].flatMap(Int.init) ?? 0
            guard (0...Self.maxPart).contains(length) else { throw BackchannelError.failed() }
            let raw = try await login.reader.read(count: length, timeout: readTimeout)
            if headers["x-if-encrypt"] == "1", let cipher = login.cipher {
                guard let plain = cipher.decrypt(raw) else { throw BackchannelError.failed() }
                body = plain
            } else {
                body = raw
            }
        } catch let error as BackchannelError {
            throw error
        } catch StreamReader.Failure.timeout {
            throw .unreachable
        } catch {
            // Closed (or reset) right after the request: another client has the speaker
            throw .busy
        }
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any], let parameters = object["params"] as? [String: Any] else { throw .failed() }
        if let code = (parameters["error_code"] as? NSNumber)?.intValue, code != 0 { throw .busy }
        let session = (parameters["session_id"] as? String) ?? (parameters["session_id"] as? NSNumber)?.stringValue
        // It goes into a header of every audio part
        guard let session, !session.isEmpty, !session.contains(where: { $0.isNewline }) else { throw .failed() }
        return session
    }

    private static let headEnd = Data("\r\n\r\n".utf8)
    private static let maxPart = 1024 * 1024

    /// `Name: value` lines, names lower-cased
    static func headers(_ lines: [String]) -> [String: String] {
        var result: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            result[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return result
    }

    /// One part to the camera: the boundary, its headers, the body (JSON ends with CRLF, MPEG-TS does not)
    static func part(_ contentType: String, _ body: Data, extra: String, trailingCRLF: Bool) -> Data {
        var data = Data("--\(boundaryName)\r\nContent-Type: \(contentType)\r\n\(extra)Content-Length: \(body.count)\r\n\r\n".utf8)
        data.append(body)
        if trailingCRLF { data.append(contentsOf: [13, 10]) }
        return data
    }
}

/// The open talk: G.711 gathered into 40 ms A-law parts of MPEG-TS. What the camera sends is dropped; its closing ends it.
final class TapoTalkLink: BackchannelLink, @unchecked Sendable {
    private let reader: StreamReader
    private let extra: String
    private let lifetime = LinkLifetime()
    private let lock = NSLock()
    private var muxer = TapoMPEGTS()
    private var pending = Data()

    init(reader: StreamReader, sessionId: String) {
        self.reader = reader
        extra = "X-If-Encrypt: 0\r\nX-Session-Id: \(sessionId)\r\n"
        reader.send(TapoTalkClient.part("audio/mp2t", TapoMPEGTS.header, extra: extra, trailingCRLF: false))
        let lifetime = lifetime
        reader.monitor(data: { _ in }, end: { lifetime.drop() })
    }

    func send(_ payload: Data, as law: G711Law) throws {
        guard lifetime.isOpen else { throw BackchannelError.unreachable }
        lock.withLock {
            pending.append(G711.transcode(payload, from: law, to: .a))
            while pending.count >= TapoTalkClient.samplesPerPart {
                let chunk = Data(pending.prefix(TapoTalkClient.samplesPerPart))
                pending = Data(pending.dropFirst(TapoTalkClient.samplesPerPart))
                reader.send(TapoTalkClient.part("audio/mp2t", muxer.audio(chunk), extra: extra, trailingCRLF: false))
            }
        }
    }

    func close() {
        if lifetime.close() { reader.close() }
    }

    func onClosed(_ handler: @escaping @Sendable () -> Void) {
        lifetime.onClosed(handler)
    }

    deinit {
        reader.close()
    }
}
