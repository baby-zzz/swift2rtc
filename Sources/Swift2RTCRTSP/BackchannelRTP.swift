import Foundation

/// RTP packets of the backchannel (RFC 3550, RFC 3551 audio): version 2, no padding, extension or CSRC, one payload per
/// packet. SSRC, first sequence number and first timestamp are random; the sequence number counts packets, the timestamp
/// samples. The first packet has the marker bit. And the sender's RTCP.
struct BackchannelPacketizer {
    let payloadType: Int
    let ssrc: UInt32
    private var sequence: UInt16
    private(set) var timestamp: UInt32
    private(set) var packetCount: UInt32 = 0
    private(set) var octetCount: UInt32 = 0

    init(payloadType: Int, ssrc: UInt32 = .random(in: .min ... .max), sequence: UInt16 = .random(in: .min ... .max),
         timestamp: UInt32 = .random(in: .min ... .max)) {
        self.payloadType = payloadType
        self.ssrc = ssrc
        self.sequence = sequence
        self.timestamp = timestamp
    }

    /// One packet with G.711 `payload` (one sample per byte)
    mutating func packet(_ payload: Data) -> Data {
        var packet = Data([0x80, UInt8((packetCount == 0 ? 0x80 : 0) | (payloadType & 0x7F)), UInt8(sequence >> 8), UInt8(sequence & 0xFF)])
        Self.append(timestamp, to: &packet)
        Self.append(ssrc, to: &packet)
        packet.append(payload)
        sequence &+= 1
        timestamp &+= UInt32(truncatingIfNeeded: payload.count)
        packetCount &+= 1
        octetCount &+= UInt32(truncatingIfNeeded: payload.count)
        return packet
    }

    /// A compound RTCP packet: the sender report of this stream at `date`, then SDES with `cname`
    func senderReport(at date: Date, cname: String) -> Data {
        var report = Data([0x80, 200, 0, 6])
        let time = date.timeIntervalSince1970
        Self.append(ssrc, to: &report)
        // NTP: seconds since 1900, then the fraction of a second
        Self.append(UInt32(truncatingIfNeeded: Int64(time) + 2_208_988_800), to: &report)
        Self.append(UInt32((time - time.rounded(.down)) * 4_294_967_295), to: &report)
        Self.append(timestamp, to: &report)
        Self.append(packetCount, to: &report)
        Self.append(octetCount, to: &report)
        let name = Data(cname.utf8.prefix(255))
        // SSRC, the CNAME item and the list's end, padded to 32 bits
        let padded = (4 + 2 + name.count + 1 + 3) / 4 * 4
        report.append(contentsOf: [0x81, 202, 0, UInt8(padded / 4)])
        var chunk = Data()
        Self.append(ssrc, to: &chunk)
        chunk.append(contentsOf: [1, UInt8(name.count)])
        chunk.append(name)
        chunk.append(Data(count: padded - chunk.count))
        report.append(chunk)
        return report
    }

    /// RTP or RTCP inside the RTSP connection (RFC 2326 10.12): `$`, the channel, a 16-bit length, the packet
    static func interleaved(channel: Int, _ packet: Data) -> Data {
        var frame = Data([0x24, UInt8(truncatingIfNeeded: channel), UInt8((packet.count >> 8) & 0xFF), UInt8(packet.count & 0xFF)])
        frame.append(packet)
        return frame
    }

    private static func append(_ value: UInt32, to data: inout Data) {
        data.append(contentsOf: [24, 16, 8, 0].map { UInt8((value >> $0) & 0xFF) })
    }
}
