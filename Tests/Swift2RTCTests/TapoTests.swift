import Foundation
import Testing
@testable import Swift2RTCCore
@testable import Swift2RTCTapo

/// The vectors come from an independent implementation of the same protocol (a Node port of go2rtc's), with a made-up
/// password, nonce and payload
struct TapoTests {
    static let password = "pw"
    static let challenge = "Digest realm=\"TP-LINK IP-Camera\", nonce=\"n0nce\", qop=\"auth\", opaque=\"op\", encrypt_type=\"3\""

    /// A Streamd: challenge, login check, the talk answer, then whatever the client streams
    final class FakeTapo: @unchecked Sendable {
        enum Talk { case accept, encrypted, taken, close, silent }

        private let lock = NSLock()
        private var _streams: [FakeDeviceStream] = []
        private var _logins: [(sha256: Bool, ok: Bool)] = []
        private var _talkRequests = 0
        let accepts: TapoHash?
        let talk: Talk
        let firstStatus: Int
        let key = TapoKey(password: TapoTests.password)

        init(accepts: TapoHash? = .sha256, talk: Talk = .accept, firstStatus: Int = 401) {
            self.accepts = accepts
            self.talk = talk
            self.firstStatus = firstStatus
        }

        var streams: [FakeDeviceStream] { lock.withLock { _streams } }
        var logins: [(sha256: Bool, ok: Bool)] { lock.withLock { _logins } }
        var talkRequests: Int { lock.withLock { _talkRequests } }

        func client(readTimeout: TimeInterval = 2, host: String = "192.168.1.64") -> TapoTalkClient {
            TapoTalkClient(host: host, connectTimeout: 2, readTimeout: readTimeout, connect: { [self] _, _ in
                let stream = FakeDeviceStream { [self] data, stream in answer(data, stream) }
                lock.withLock { _streams.append(stream) }
                return stream
            })
        }

        private func answer(_ data: Data, _ stream: FakeDeviceStream) {
            let text = String(decoding: data, as: UTF8.self)
            if text.hasPrefix("POST /stream HTTP/1.1") {
                guard let line = text.components(separatedBy: "\r\n").first(where: { $0.hasPrefix("Authorization: ") }) else {
                    return stream.reply("HTTP/1.1 \(firstStatus) Unauthorized\r\nWWW-Authenticate: \(TapoTests.challenge)\r\nContent-Length: 0\r\n\r\n")
                }
                let parameters = HTTPDigest.parameters(String(line.dropFirst("Authorization: Digest ".count)))
                let challenge = TapoDigest.challenge(TapoTests.challenge)!
                let cnonce = parameters["cnonce"] ?? ""
                let sha = parameters["response"] == TapoDigest.response(challenge, hashed: key.sha256, cnonce: cnonce)
                let wanted: String? = accepts.map { key.hashed($0) }
                let ok = wanted.map { parameters["response"] == TapoDigest.response(challenge, hashed: $0, cnonce: cnonce) } ?? false
                lock.withLock { _logins.append((sha, ok)) }
                let exchange = talk == .encrypted ? "Key-Exchange: nonce=\"kx\", username=\"admin\"\r\n" : ""
                stream.reply(ok ? "HTTP/1.1 200 OK\r\n\(exchange)Content-Length: 0\r\n\r\n" : "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n")
            } else if text.contains("\"talk\"") {
                lock.withLock { _talkRequests += 1 }
                var body = Data((talk == .taken ? "{\"params\":{\"error_code\":-40}}" : "{\"params\":{\"error_code\":0,\"session_id\":\"7\"}}").utf8)
                var header = ""
                switch talk {
                case .close: return stream.drop()
                case .silent: return
                case .encrypted:
                    // AES-128-CBC of the same JSON under MD5("kx:<sha256>") / MD5("admin:kx")
                    body = Data(base64Encoded: "c2AFDyypIgxXGctAP5Fof6bu6+AKqi16jj3PXKrBK02whC0ZINub9oXCQVziF+0N")!
                    header = "X-If-Encrypt: 1\r\n"
                case .accept, .taken: break
                }
                stream.reply("--device-stream-boundary--\r\nContent-Type: application/json\r\n\(header)Content-Length: \(body.count)\r\n\r\n")
                stream.reply(body)
            }
        }
    }

    static func openError(_ fake: FakeTapo, key: TapoKey = TapoKey(password: password), readTimeout: TimeInterval = 2) async -> BackchannelError? {
        do {
            _ = try await fake.client(readTimeout: readTimeout).open(key)
            return nil
        } catch {
            return error
        }
    }

    @Test func theKeyAndTheDigestMatchTheVectors() throws {
        let key = TapoKey(password: Self.password)
        #expect(key.sha256 == "30C952FAB122C3F9759F02A6D95C3758B246B4FEE239957B2D4FEE46E26170C4")
        #expect(key.md5 == "8FE4C11451281C094A6578E6DDBF5EED")
        #expect(!"\(key)".contains(key.md5))
        let challenge = try #require(TapoDigest.challenge(Self.challenge))
        #expect(TapoDigest.authorization(challenge, hashed: key.sha256, cnonce: "0123456789abcdef")
            == "Digest username=\"admin\", realm=\"TP-LINK IP-Camera\", nonce=\"n0nce\", uri=\"/stream\", qop=auth, nc=00000001, cnonce=\"0123456789abcdef\", "
            + "response=\"1bddbb5475705aa92f37a3b20649d5ac\", opaque=\"op\", algorithm=MD5")
        #expect(TapoDigest.firstHash(challenge, key) == .sha256)
        #expect(TapoDigest.firstHash(challenge, TapoKey(sha256: key.sha256, md5: key.md5, md5Preferred: true)) == .md5)
        #expect(TapoDigest.challenge("Basic realm=\"x\"") == nil)
    }

    @Test func theTransportStreamIsByteForByteGo2rtcs() {
        var muxer = TapoMPEGTS()
        #expect(sha256Hex(TapoMPEGTS.header) == "487640e9d0048582a0da18e3a1aef3984f83d7b3259ca84a0c863073523a2def")
        let payload = Data((0..<320).map { UInt8($0 & 255) })
        #expect(sha256Hex(muxer.audio(payload)) == "e833cc9a25e354cfe833c31faee0fb3ce96c8557fc9a17982c422c550ba9428c")
        #expect(sha256Hex(muxer.audio(payload.prefix(100))) == "fd2dce489a7402b901c32f7a9df8d51fb35a372d597b9cb6f074893f348b22cc")
    }

    @Test func opensTheTalkAndStreamsAlawParts() async throws {
        let fake = FakeTapo()
        let talk = try await fake.client().open(TapoKey(password: Self.password))
        #expect(talk.hash == .sha256)
        #expect(fake.logins.map(\.ok) == [true])
        #expect(fake.talkRequests == 1)
        let stream = try #require(fake.streams.first)
        #expect(stream.sentText.contains("Host: 192.168.1.64:8800\r\n"))
        #expect(!stream.sentText.contains(TapoKey(password: Self.password).sha256))
        #expect(stream.sent.range(of: TapoMPEGTS.header) != nil)
        let before = stream.sent.count
        // 20 ms is half a part: nothing yet; the second block completes it
        try talk.link.send(Data(repeating: 0xFF, count: 160), as: .mu)
        #expect(stream.sent.count == before)
        try talk.link.send(Data(repeating: 0xFF, count: 160), as: .mu)
        var muxer = TapoMPEGTS()
        let silence = Data(repeating: G711.encode(0, law: .a), count: 320)
        let part = TapoTalkClient.part("audio/mp2t", muxer.audio(silence), extra: "X-If-Encrypt: 0\r\nX-Session-Id: 7\r\n", trailingCRLF: false)
        #expect(stream.sent.dropFirst(before) == part)
    }

    @Test func closingTearsTheConnectionDownAndReportsNothing() async throws {
        let fake = FakeTapo()
        let talk = try await fake.client().open(TapoKey(password: Self.password))
        let dropped = Flag()
        talk.link.onClosed { dropped.set() }
        talk.link.close()
        talk.link.close()
        try await waitUntil("cancelled") { fake.streams.first?.cancelled == true }
        #expect(dropped.count == 0)
        #expect(throws: BackchannelError.unreachable) { try talk.link.send(Data(count: 160), as: .mu) }
    }

    @Test func theCameraClosingIsReportedOnceEvenToALateListener() async throws {
        let fake = FakeTapo()
        let talk = try await fake.client().open(TapoKey(password: Self.password))
        fake.streams[0].drop()
        try await waitUntil("dropped") { (try? talk.link.send(Data(count: 160), as: .mu)) == nil }
        let dropped = Flag()
        talk.link.onClosed { dropped.set() }
        #expect(dropped.count == 1)
    }

    @Test func aWrongPasswordIsTriedWithSha256ThenOnceWithMd5AndNeverMore() async {
        let fake = FakeTapo(accepts: nil)
        #expect(await Self.openError(fake) == .unauthorized)
        #expect(fake.logins.count == 2)
        #expect(fake.logins[0].sha256)
        #expect(!fake.logins[1].sha256)
        #expect(fake.streams.count == 2)
    }

    @Test func aCameraThatWantsMd5IsRememberedByTheCaller() async throws {
        let fake = FakeTapo(accepts: .md5)
        let talk = try await fake.client().open(TapoKey(password: Self.password))
        #expect(talk.hash == .md5)
        #expect(fake.logins.map(\.ok) == [false, true])
        var key = TapoKey(password: Self.password)
        key.md5Preferred = true
        let again = FakeTapo(accepts: .md5)
        _ = try await again.client().open(key)
        #expect(again.logins.map(\.ok) == [true])
        // A preferred MD5 that is refused is one attempt
        let refused = FakeTapo(accepts: nil)
        #expect(await Self.openError(refused, key: key) == .unauthorized)
        #expect(refused.logins.count == 1)
    }

    @Test func aCameraThatRefusesTheTalkIsBusy() async {
        #expect(await Self.openError(FakeTapo(talk: .taken)) == .busy)
        #expect(await Self.openError(FakeTapo(talk: .close)) == .busy)
    }

    @Test func silenceAndOddAnswersAreTheirOwnErrors() async {
        #expect(await Self.openError(FakeTapo(talk: .silent), readTimeout: 0.2) == .unreachable)
        #expect(await Self.openError(FakeTapo(firstStatus: 200)) == .failed(status: 200))
    }

    @Test func anEncryptedTalkAnswerIsDecrypted() async throws {
        let talk = try await FakeTapo(talk: .encrypted).client().open(TapoKey(password: Self.password))
        talk.link.close()
    }

    @Test func onlyAddressesThatMayBeConnectedToAre() async {
        let fake = FakeTapo()
        for host in ["8.8.8.8", "camera.example", "127.0.0.1"] {
            let client = fake.client(host: host)
            #expect(await client.isReachable() == false)
        }
        #expect(fake.streams.isEmpty)
        #expect(await fake.client().isReachable())
    }

    @Test func aRefusedOrSilentConnectionIsUnreachable() async {
        for (refuses, silent) in [(true, false), (false, true)] {
            let client = TapoTalkClient(host: "192.168.1.64", connectTimeout: 0.2, connect: { _, _ in FakeDeviceStream(refuses: refuses, silent: silent) })
            #expect(await client.isReachable() == false)
        }
    }

    @Test func talksOverARealTcpConnection() async throws {
        let server = try await LoopbackHTTPServer.start { _ in "HTTP/1.1 500 Nope\r\nContent-Length: 0\r\n\r\n" }
        defer { server.stop() }
        let client = TapoTalkClient(host: "127.0.0.1", port: server.port, allows: { _ in true })
        #expect(await client.isReachable())
        await #expect(throws: BackchannelError.failed(status: 500)) { try await client.open(TapoKey(password: Self.password)) }
    }
}
