import Foundation

/// The speaker media of an ONVIF camera that this library can send to
public struct BackchannelMedia: Equatable, Sendable {
    /// Its control URL (SETUP goes there)
    public var control: String
    public var law: G711Law
    public var payloadType: Int

    public init(control: String, law: G711Law, payloadType: Int) {
        self.control = control
        self.law = law
        self.payloadType = payloadType
    }
}

/// What a DESCRIBE with the backchannel requirement showed
public struct BackchannelOffer: Equatable, Sendable {
    /// The backchannel to use, or nil when there is none this library can send to
    public var media: BackchannelMedia?
    /// The encodings of every `sendonly` audio media (e.g. `MPEG4-GENERIC`, `G726-32`): why `media` is nil
    public var offered: [String]
    /// The session's aggregate control URL (PLAY and TEARDOWN go there)
    public var aggregate: String

    public init(media: BackchannelMedia?, offered: [String], aggregate: String) {
        self.media = media
        self.offered = offered
        self.aggregate = aggregate
    }

    /// Reads an ONVIF camera's SDP (ONVIF Streaming Specification 5.3, "Back channel connection"): the backchannel is an
    /// audio media the camera marks `a=sendonly` (the client sends, the camera receives). Of its payload types the first
    /// G.711 µ-law or A-law at 8 kHz mono is used (`a=rtpmap`, or the static types 0 and 8), in the camera's order.
    /// Relative control URLs are taken against `base` (the DESCRIBE's Content-Base or Content-Location, else the request URL).
    public static func parse(_ sdp: String, base: String) -> BackchannelOffer {
        var session: [String] = []
        var sections: [[String]] = []
        for raw in sdp.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("m=") {
                sections.append([line])
            } else if sections.isEmpty {
                session.append(line)
            } else {
                sections[sections.count - 1].append(line)
            }
        }
        let aggregate = attributes("control", session).first.map { RTSPRequest.controlURL($0, base: base) } ?? base
        var offered: [String] = []
        var media: BackchannelMedia?
        for section in sections {
            let parts = section[0].dropFirst(2).split(separator: " ")
            guard parts.first == "audio", section.contains(where: { $0.lowercased() == "a=sendonly" }) else { continue }
            var rtpmaps: [Int: [String]] = [:]
            for value in attributes("rtpmap", section) {
                let pair = value.split(separator: " ", maxSplits: 1)
                guard pair.count == 2, let type = Int(pair[0]) else { continue }
                rtpmaps[type] = pair[1].trimmingCharacters(in: .whitespaces).components(separatedBy: "/")
            }
            let control = attributes("control", section).first.map { RTSPRequest.controlURL($0, base: aggregate) } ?? aggregate
            for type in parts.dropFirst(3).compactMap({ Int($0) }) {
                let format = rtpmaps[type] ?? (type == 0 ? ["PCMU", "8000"] : type == 8 ? ["PCMA", "8000"] : nil)
                let name = format?.first ?? "\(type)"
                if !offered.contains(name) { offered.append(name) }
                guard media == nil, let format, format.count >= 2, format[1] == "8000", format.count < 3 || format[2] == "1" else { continue }
                switch name.uppercased() {
                case "PCMU": media = BackchannelMedia(control: control, law: .mu, payloadType: type)
                case "PCMA": media = BackchannelMedia(control: control, law: .a, payloadType: type)
                default: break
                }
            }
        }
        return BackchannelOffer(media: media, offered: offered, aggregate: aggregate)
    }

    private static func attributes(_ name: String, _ lines: [String]) -> [String] {
        let prefix = "a=\(name):"
        return lines.filter { $0.lowercased().hasPrefix(prefix) }.map { $0.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces) }
    }
}
