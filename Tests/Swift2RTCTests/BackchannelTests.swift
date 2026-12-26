import Foundation
import Testing
@testable import Swift2RTCCore
@testable import Swift2RTCRTSP

struct BackchannelSDPTests {
    static let sdp = """
    v=0
    o=- 0 0 IN IP4 192.168.1.64
    s=Camera
    a=control:*
    m=video 0 RTP/AVP 96
    a=rtpmap:96 H264/90000
    a=control:trackID=0
    a=recvonly
    m=audio 0 RTP/AVP 0
    a=control:trackID=1
    a=recvonly
    m=audio 0 RTP/AVP 97 8 0
    a=rtpmap:97 MPEG4-GENERIC/16000/1
    a=control:trackID=5
    a=sendonly
    """

    @Test func picksTheFirstG711OfTheSendonlyMediaInTheCamerasOrder() {
        let offer = BackchannelOffer.parse(Self.sdp, base: "rtsp://192.168.1.64/live/")
        #expect(offer.media == BackchannelMedia(control: "rtsp://192.168.1.64/live/trackID=5", law: .a, payloadType: 8))
        #expect(offer.offered == ["MPEG4-GENERIC", "PCMA", "PCMU"])
        #expect(offer.aggregate == "rtsp://192.168.1.64/live/")
    }

    @Test func noSendonlyMediaOrNoG711IsNoBackchannel() {
        #expect(BackchannelOffer.parse("m=audio 0 RTP/AVP 0\na=recvonly", base: "rtsp://c/") == BackchannelOffer(media: nil, offered: [], aggregate: "rtsp://c/"))
        let aac = "m=audio 0 RTP/AVP 97 98\na=rtpmap:97 MPEG4-GENERIC/16000\na=rtpmap:98 PCMU/16000\na=sendonly"
        let offer = BackchannelOffer.parse(aac, base: "rtsp://c/")
        #expect(offer.media == nil)
        #expect(offer.offered == ["MPEG4-GENERIC", "PCMU"])
    }
}

struct BackchannelRTPTests {
    @Test func packetsCountSequenceAndSamplesAndMarkOnlyTheFirst() {
        var packetizer = BackchannelPacketizer(payloadType: 8, ssrc: 0x01020304, sequence: 0xFFFF, timestamp: 0xFFFF_FFF0)
        let first = packetizer.packet(Data(repeating: 1, count: 160))
        #expect(Array(first.prefix(12)) == [0x80, 0x88, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xF0, 1, 2, 3, 4])
        let second = packetizer.packet(Data(repeating: 1, count: 160))
        #expect(Array(second.prefix(8)) == [0x80, 8, 0, 0, 0, 0, 0, 144])
        let report = packetizer.senderReport(at: Date(timeIntervalSince1970: 1.5), cname: "swift2rtc-test")
        #expect(Array(report.prefix(16)) == [0x80, 200, 0, 6, 1, 2, 3, 4, 0x83, 0xAA, 0x7E, 0x81, 0x7F, 0xFF, 0xFF, 0xFF])
        #expect(Array(report[20..<28]) == [0, 0, 0, 2, 0, 0, 1, 64])
        #expect(report.count.isMultiple(of: 4))
        #expect(Array(report[28..<32]) == [0x81, 202, 0, UInt8((report.count - 32) / 4)])
    }
}

struct RTSPBackchannelClientTests {
    static let password = "fake-password"

    /// An ONVIF camera: Digest, the backchannel DESCRIBE, SETUP and PLAY
    final class Camera: @unchecked Sendable {
        struct Behaviour {
            var describe = 200
            var setup = 200
            var play = 200
            var sendonly = true
            var basic = false
            var refusesGetParameter = false
            var silent = false
            var timeout = "20"
            var unsupportedHeader = false
        }

        private let lock = NSLock()
        private var _requests: [String] = []
        private var _streams: [FakeDeviceStream] = []
        let behaviour: Behaviour

        init(_ behaviour: Behaviour = Behaviour()) { self.behaviour = behaviour }

        var requests: [String] { lock.withLock { _requests } }
        var streams: [FakeDeviceStream] { lock.withLock { _streams } }
        var methods: [String] { requests.map { String($0.prefix { $0 != " " }) } }
        /// What the client sent inside the connection after PLAY
        var binary: Data {
            guard let sent = streams.last?.sent, let start = sent.firstIndex(of: 0x24) else { return Data() }
            return Data(sent[start...])
        }

        func client(password: String = RTSPBackchannelClientTests.password, readTimeout: TimeInterval = 2, minKeepAlive: TimeInterval = 5) -> RTSPBackchannelClient {
            RTSPBackchannelClient(url: "rtsp://admin:\(password)@192.168.1.64:554/live", connectTimeout: 2, readTimeout: readTimeout, minKeepAlive: minKeepAlive,
                                  connect: { [self] _, _ in
                                      let stream = FakeDeviceStream { [self] data, stream in answer(data, stream) }
                                      lock.withLock { _streams.append(stream) }
                                      return stream
                                  })
        }

        private func answer(_ data: Data, _ stream: FakeDeviceStream) {
            guard data.first != 0x24 else { return }
            let request = String(decoding: data, as: UTF8.self)
            lock.withLock { _requests.append(request) }
            if behaviour.silent { return }
            var lines = request.components(separatedBy: "\r\n")
            let start = lines.removeFirst().split(separator: " ")
            var headers: [String: String] = [:]
            for line in lines {
                guard let colon = line.firstIndex(of: ":") else { continue }
                headers[String(line[..<colon])] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            let method = String(start[0])
            let cseq = headers["CSeq"] ?? "0"
            func reply(_ status: Int, _ extra: [String] = [], body: String = "") {
                var text = "RTSP/1.0 \(status) X\r\nCSeq: \(cseq)\r\n" + extra.map { $0 + "\r\n" }.joined()
                if !body.isEmpty { text += "Content-Length: \(body.utf8.count)\r\n" }
                stream.reply(text + "\r\n" + body)
            }
            if !authorized(method, String(start[1]), headers["Authorization"]) {
                return reply(401, [behaviour.basic ? "WWW-Authenticate: Basic realm=\"cam\"" : "WWW-Authenticate: Digest realm=\"cam\", nonce=\"n1\""])
            }
            switch method {
            case "DESCRIBE":
                if behaviour.describe != 200 { return reply(behaviour.describe, behaviour.unsupportedHeader ? ["Unsupported: www.onvif.org/ver20/backchannel"] : []) }
                let direction = behaviour.sendonly ? "a=sendonly" : "a=recvonly"
                // Interleaved data before the answer is skipped
                stream.reply(Data([0x24, 0, 0, 1, 9]))
                reply(200, ["Content-Type: application/sdp", "Content-Base: rtsp://192.168.1.64:554/live/"],
                      body: "v=0\r\nm=audio 0 RTP/AVP 8\r\na=rtpmap:8 PCMA/8000\r\na=control:trackID=9\r\n\(direction)\r\n")
            case "SETUP": reply(behaviour.setup, ["Session: abc;timeout=\(behaviour.timeout)", "Transport: RTP/AVP/TCP;unicast;interleaved=4-5"])
            case "PLAY": reply(behaviour.play)
            case "GET_PARAMETER": reply(behaviour.refusesGetParameter ? 405 : 200)
            default: reply(200)
            }
        }

        private func authorized(_ method: String, _ uri: String, _ header: String?) -> Bool {
            guard let header else { return false }
            if behaviour.basic { return header == HTTPDigest.basic(OnvifCredentials(username: "admin", password: RTSPBackchannelClientTests.password)) }
            let parameters = HTTPDigest.parameters(String(header.dropFirst("Digest ".count)))
            let ha1 = HTTPDigest.md5("admin:cam:\(RTSPBackchannelClientTests.password)")
            return parameters["response"] == HTTPDigest.md5("\(ha1):n1:\(HTTPDigest.md5("\(method):\(uri)"))")
        }
    }

    static func openError(_ camera: Camera, password: String = password) async -> BackchannelError? {
        do {
            _ = try await camera.client(password: password, readTimeout: 0.3).open()
            return nil
        } catch {
            return error
        }
    }

    @Test func describesSetsUpAndPlaysOnlyTheBackchannelThenSendsAndTearsDown() async throws {
        let camera = Camera()
        let link = try await camera.client().open()
        #expect(camera.methods == ["DESCRIBE", "DESCRIBE", "SETUP", "PLAY"])
        #expect(camera.requests.allSatisfy { $0.contains("Require: www.onvif.org/ver20/backchannel\r\n") })
        #expect(camera.requests.allSatisfy { !$0.contains(Self.password) })
        #expect(camera.requests[2].hasPrefix("SETUP rtsp://192.168.1.64:554/live/trackID=9 "))
        #expect(camera.requests[2].contains("Transport: RTP/AVP/TCP;unicast;interleaved=0-1\r\n"))
        #expect(camera.requests[3].hasPrefix("PLAY rtsp://192.168.1.64:554/live/ "))
        #expect(camera.requests[3].contains("Session: abc\r\n"))

        try link.send(Data(repeating: 0xFF, count: 160), as: .mu)
        try link.send(Data(repeating: 0xFF, count: 160), as: .mu)
        let sent = camera.binary
        // RTP on the camera's channel 4 with A-law, the first report on channel 5, then the second packet
        #expect(Array(sent.prefix(4)) == [0x24, 4, 0, 172])
        #expect(sent.dropFirst(16).prefix(160) == Data(repeating: G711.encode(0, law: .a), count: 160))
        #expect(sent.dropFirst(176).prefix(2) == Data([0x24, 5]))

        link.close()
        link.close()
        try await waitUntil("closed") { camera.streams.last?.cancelled == true }
        #expect(camera.methods.last == "TEARDOWN")
        #expect(camera.methods.filter { $0 == "TEARDOWN" }.count == 1)
        #expect(throws: BackchannelError.unreachable) { try link.send(Data(count: 160), as: .mu) }
    }

    @Test func basicOnlyWhenTheCameraOffersNothingElse() async throws {
        let link = try await Camera(.init(basic: true)).client().open()
        link.close()
    }

    @Test func theCapabilityCheckOnlyDescribes() async throws {
        let camera = Camera()
        let offer = try await camera.client().describe()
        #expect(offer.media?.law == .a)
        #expect(camera.methods == ["DESCRIBE", "DESCRIBE"])
        try await waitUntil("closed") { camera.streams.last?.cancelled == true }
    }

    @Test func refusalsHaveTheirOwnErrors() async {
        #expect(await Self.openError(Camera(), password: "wrong") == .unauthorized)
        #expect(await Self.openError(Camera(.init(describe: 551))) == .unsupported)
        #expect(await Self.openError(Camera(.init(describe: 400, unsupportedHeader: true))) == .unsupported)
        #expect(await Self.openError(Camera(.init(describe: 400))) == .failed(status: 400))
        #expect(await Self.openError(Camera(.init(sendonly: false))) == .unsupported)
        #expect(await Self.openError(Camera(.init(setup: 461))) == .unsupported)
        for status in [453, 486, 503] {
            #expect(await Self.openError(Camera(.init(setup: status))) == .busy)
            #expect(await Self.openError(Camera(.init(play: status))) == .busy)
        }
        #expect(await Self.openError(Camera(.init(play: 500))) == .failed(status: 500))
        #expect(await Self.openError(Camera(.init(silent: true))) == .unreachable)
    }

    @Test func addressesThatMayNotBeConnectedToGetNothing() async {
        let client = RTSPBackchannelClient(url: "rtsp://8.8.8.8/live", connect: { _, _ in FakeDeviceStream() })
        await #expect(throws: BackchannelError.unreachable) { try await client.describe() }
    }

    @Test func keepsTheSessionAliveAndFallsBackToOptions() async throws {
        let camera = Camera(.init(refusesGetParameter: true, timeout: "0.2"))
        let link = try await camera.client(minKeepAlive: 0.05).open()
        try await waitUntil("keep-alives") { camera.methods.contains("OPTIONS") }
        #expect(camera.methods.firstIndex(of: "GET_PARAMETER")! < camera.methods.firstIndex(of: "OPTIONS")!)
        link.close()
    }

    @Test func theCameraClosingIsReported() async throws {
        let camera = Camera()
        let link = try await camera.client().open()
        let dropped = Flag()
        link.onClosed { dropped.set() }
        camera.streams.last?.drop()
        try await waitUntil("reported") { dropped.count == 1 }
        #expect(throws: BackchannelError.unreachable) { try link.send(Data(count: 160), as: .mu) }
    }
}
