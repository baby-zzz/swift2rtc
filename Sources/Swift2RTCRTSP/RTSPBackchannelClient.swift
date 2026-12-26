import Foundation

/// The ONVIF audio backchannel over RTSP (ONVIF Streaming Specification 5.3, RFC 2326), a session of its own next to any
/// player: DESCRIBE with `Require: www.onvif.org/ver20/backchannel` (the camera then lists its `sendonly` audio media), SETUP
/// of that media only, RTP/AVP/TCP interleaved, PLAY, then RTP from the client inside the connection and an RTCP sender
/// report every 5 s. Digest authentication; Basic only when the camera offers nothing else (check that the device is the
/// camera before, since Basic sends the password). Keep-alive with GET_PARAMETER (OPTIONS for cameras that refuse it) at half
/// the session timeout; TEARDOWN on close. G.711 only.
///
/// The URL may carry the login as user info: it is taken out and never sent in a request line or logged.
public struct RTSPBackchannelClient: Sendable {
    public static let requirement = "www.onvif.org/ver20/backchannel"

    private let url: String
    private let credentials: OnvifCredentials?
    private let host: String
    private let port: UInt16
    private let connectTimeout: TimeInterval
    private let readTimeout: TimeInterval
    private let minKeepAlive: TimeInterval
    private let userAgent: String
    private let allows: @Sendable (InetAddress) -> Bool
    private let logger: any Swift2RTCLogger
    private let makeStream: @Sendable (String, UInt16) -> any RTSPByteStream

    /// - Parameters:
    ///   - url: `rtsp://` with the camera's IP address (no names) and optional user info (percent-encoded)
    ///   - minKeepAlive: the shortest keep-alive interval (tests shorten it)
    ///   - allows: which addresses may be connected to (by default private ones)
    ///   - connect: opens the byte stream (TCP; a scripted camera in tests)
    public init(url: String, connectTimeout: TimeInterval = 3, readTimeout: TimeInterval = 5, minKeepAlive: TimeInterval = 5,
                userAgent: String = RTSPRequest.defaultUserAgent, allows: @escaping @Sendable (InetAddress) -> Bool = { $0.isPrivate },
                logger: any Swift2RTCLogger = NoopLogger(),
                connect: @escaping @Sendable (String, UInt16) -> any RTSPByteStream = { NWByteStream(host: $0, port: $1) }) {
        let (bare, credentials) = RTSPURLs.split(url)
        self.url = bare
        self.credentials = credentials
        let components = URLComponents(string: bare)
        host = (components?.host ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        port = UInt16(clamping: components?.port ?? 554)
        self.connectTimeout = connectTimeout
        self.readTimeout = readTimeout
        self.minKeepAlive = minKeepAlive
        self.userAgent = userAgent
        self.allows = allows
        self.logger = logger
        makeStream = connect
    }

    /// DESCRIBE with the backchannel requirement only: does the camera have one (the capability check)
    public func describe() async throws(BackchannelError) -> BackchannelOffer {
        let connection = try await connect()
        defer { connection.reader.close() }
        return try await describe(connection)
    }

    /// DESCRIBE, SETUP of the backchannel, PLAY: the open link
    public func open() async throws(BackchannelError) -> any BackchannelLink {
        let connection = try await connect()
        do {
            let offer = try await describe(connection)
            guard let media = offer.media else { throw BackchannelError.unsupported }
            let setup = try await connection.exchange("SETUP", url: media.control, headers: [
                ("Transport", RTSPRequest.tcpTransport(channel: 0)), ("Require", Self.requirement),
            ])
            if setup.status == 461 { throw BackchannelError.unsupported }
            try Self.check(setup.status)
            guard let session = setup.sessionId else { throw BackchannelError.failed(status: setup.status) }
            let channel = RTSPRequest.interleavedChannel(setup.header("Transport")) ?? 0
            let play = try await connection.exchange("PLAY", url: offer.aggregate, headers: [
                ("Session", session), ("Range", "npt=0.000-"), ("Require", Self.requirement),
            ])
            try Self.check(play.status)
            logger.log(.info, "backchannel open (\(media.law == .mu ? "PCMU" : "PCMA"))")
            return RTSPBackchannelLink(connection: connection, media: media, session: session, aggregate: offer.aggregate, channel: channel,
                                       keepAlive: max(minKeepAlive, min(30, setup.sessionTimeout / 2)), logger: logger)
        } catch let error as BackchannelError {
            connection.reader.close()
            throw error
        } catch {
            connection.reader.close()
            throw .unreachable
        }
    }

    /// 453 Not Enough Bandwidth, 486 Busy Here, 503 Service Unavailable: the speaker is taken
    private static func check(_ status: Int) throws(BackchannelError) {
        if status == 453 || status == 486 || status == 503 { throw .busy }
        if status == 401 { throw .unauthorized }
        if status != 200 { throw .failed(status: status) }
    }

    private func connect() async throws(BackchannelError) -> RTSPBackchannelConnection {
        guard let address = InetAddress(host), allows(address) else { throw .unreachable }
        let reader = StreamReader(stream: makeStream(address.hostWithScope, port))
        do {
            try await reader.connect(timeout: connectTimeout)
        } catch {
            reader.close()
            throw .unreachable
        }
        return RTSPBackchannelConnection(reader: reader, credentials: credentials, userAgent: userAgent, timeout: readTimeout)
    }

    private func describe(_ connection: RTSPBackchannelConnection) async throws(BackchannelError) -> BackchannelOffer {
        let response: RTSPResponse
        do {
            response = try await connection.exchange("DESCRIBE", url: url, headers: [("Accept", "application/sdp"), ("Require", Self.requirement)])
        } catch {
            throw .unreachable
        }
        switch response.status {
        case 200: break
        case 401: throw .unauthorized
        // 551 Option not supported: the camera does not know the feature tag (it names it in Unsupported)
        case 551: throw .unsupported
        default: throw response.header("Unsupported") != nil ? .unsupported : .failed(status: response.status)
        }
        let base = response.header("Content-Base") ?? response.header("Content-Location") ?? url
        return BackchannelOffer.parse(String(decoding: response.body, as: UTF8.self), base: base)
    }
}

/// The parser of one connection's bytes (used on the reader's queue only)
private final class ParserBox: @unchecked Sendable {
    var parser = RTSPStreamParser()

    func responses(_ data: Data) throws -> [RTSPResponse] {
        parser.append(data)
        var found: [RTSPResponse] = []
        while let frame = try parser.next() {
            if case .response(let response) = frame { found.append(response) }
        }
        return found
    }
}

/// One RTSP connection: requests with CSeq and the login, responses matched by CSeq
private final class RTSPBackchannelConnection: @unchecked Sendable {
    let reader: StreamReader
    let parser = ParserBox()
    private let credentials: OnvifCredentials?
    private let userAgent: String
    private let timeout: TimeInterval
    private let lock = NSLock()
    private var cseq = 0
    private var challenge: HTTPDigest.Challenge?
    private var basic = false
    private var nonceCount = 0

    init(reader: StreamReader, credentials: OnvifCredentials?, userAgent: String, timeout: TimeInterval) {
        self.reader = reader
        self.credentials = credentials
        self.userAgent = userAgent
        self.timeout = timeout
    }

    /// Writes a request (keep-alive and TEARDOWN do not wait for the answer); its CSeq
    @discardableResult
    func send(_ method: String, url: String, headers: [(String, String)]) -> Int {
        let (sequence, data) = lock.withLock {
            cseq += 1
            var all = headers
            if let authorization = authorization(method: method, url: url) { all.append(("Authorization", authorization)) }
            return (cseq, RTSPRequest.make(method, url: url, cseq: cseq, headers: all, userAgent: userAgent))
        }
        reader.send(data)
        return sequence
    }

    /// A request and its response (interleaved data before it is skipped); a 401 is answered once with the login, and a
    /// stale nonce once with the new one
    func exchange(_ method: String, url: String, headers: [(String, String)]) async throws -> RTSPResponse {
        var response = try await answer(to: send(method, url: url, headers: headers))
        guard response.status == 401, credentials != nil, authenticate(response.header("WWW-Authenticate")) else { return response }
        response = try await answer(to: send(method, url: url, headers: headers))
        return response
    }

    private func answer(to sequence: Int) async throws -> RTSPResponse {
        let parser = parser
        return try await reader.wait(timeout: timeout) { buffer in
            let data = buffer
            buffer = Data()
            return try parser.responses(data).first { $0.cseq == nil || $0.cseq == sequence }
        }
    }

    /// Takes the challenge of a 401; false when there is nothing new to try
    private func authenticate(_ header: String?) -> Bool {
        lock.withLock {
            if let digest = HTTPDigest.parseChallenge(header) {
                guard digest.nonce != challenge?.nonce else { return false }
                challenge = digest
                nonceCount = 0
                return true
            }
            guard !basic, challenge == nil, header?.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("basic") == true else { return false }
            basic = true
            return true
        }
    }

    private func authorization(method: String, url: String) -> String? {
        guard let credentials else { return nil }
        if let challenge {
            nonceCount += 1
            return HTTPDigest.authorization(challenge, credentials: credentials, method: method, uri: url, cnonce: HTTPDigest.cnonce(), nonceCount: nonceCount)
        }
        return basic ? HTTPDigest.basic(credentials) : nil
    }
}

/// The playing backchannel: RTP out, keep-alives, the camera's messages read and dropped, TEARDOWN on close
private final class RTSPBackchannelLink: BackchannelLink, @unchecked Sendable {
    private static let reportInterval: TimeInterval = 5

    private let connection: RTSPBackchannelConnection
    private let law: G711Law
    private let session: String
    private let aggregate: String
    private let channel: Int
    private let lifetime = LinkLifetime()
    private let lock = NSLock()
    private var packetizer: BackchannelPacketizer
    private var lastReport: Date?
    private let cname = "swift2rtc-\(HTTPDigest.cnonce().prefix(8))"
    private let timer: DispatchSourceTimer
    private let keepAliveWithOptions = OSFlag()

    init(connection: RTSPBackchannelConnection, media: BackchannelMedia, session: String, aggregate: String, channel: Int, keepAlive: TimeInterval,
         logger: any Swift2RTCLogger) {
        self.connection = connection
        law = media.law
        self.session = session
        self.aggregate = aggregate
        self.channel = channel
        packetizer = BackchannelPacketizer(payloadType: media.payloadType)
        timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "swift2rtc.backchannel.keepalive"))
        let lifetime = lifetime
        let parser = connection.parser
        let refused = keepAliveWithOptions
        let timer = timer
        connection.reader.monitor(data: { data in
            do {
                // After PLAY only keep-alives are answered: a camera that refuses GET_PARAMETER gets OPTIONS from now on
                if try parser.responses(data).contains(where: { $0.status >= 400 }) { refused.set() }
            } catch {
                timer.cancel()
                lifetime.drop()
            }
        }, end: {
            logger.log(.info, "backchannel dropped")
            timer.cancel()
            lifetime.drop()
        })
        timer.schedule(deadline: .now() + keepAlive, repeating: keepAlive)
        timer.setEventHandler { [weak connection] in
            guard lifetime.isOpen else { return }
            connection?.send(refused.isSet ? "OPTIONS" : "GET_PARAMETER", url: aggregate, headers: [("Session", session)])
        }
        timer.resume()
    }

    func send(_ payload: Data, as law: G711Law) throws {
        guard lifetime.isOpen else { throw BackchannelError.unreachable }
        lock.withLock {
            var out = BackchannelPacketizer.interleaved(channel: channel, packetizer.packet(G711.transcode(payload, from: law, to: self.law)))
            let now = Date()
            if lastReport.map({ now.timeIntervalSince($0) >= Self.reportInterval }) ?? true {
                lastReport = now
                out.append(BackchannelPacketizer.interleaved(channel: channel + 1, packetizer.senderReport(at: now, cname: cname)))
            }
            connection.reader.send(out)
        }
    }

    func close() {
        guard lifetime.close() else { return }
        timer.cancel()
        connection.send("TEARDOWN", url: aggregate, headers: [("Session", session)])
        connection.reader.close(after: 0.2)
    }

    func onClosed(_ handler: @escaping @Sendable () -> Void) {
        lifetime.onClosed(handler)
    }

    deinit {
        timer.cancel()
        connection.reader.close()
    }
}

/// A flag set on one thread and read on another
private final class OSFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
