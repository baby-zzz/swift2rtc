import Foundation

/// The two laws of ITU-T G.711 (8 kHz, one byte per sample): what camera speakers take
public enum G711Law: Sendable {
    /// µ-law (PCMU, RTP payload type 0)
    case mu
    /// A-law (PCMA, RTP payload type 8)
    case a
}

/// G.711 between bytes and 16-bit linear samples, after the segment tables of the reference implementation (Sun
/// Microsystems' public-domain g711.c)
public enum G711 {
    private static let muBias = 0x84
    private static let muClip = 8_159

    public static func encode(_ sample: Int16, law: G711Law) -> UInt8 {
        var value = Int(sample)
        switch law {
        case .mu:
            value >>= 2
            let mask = value < 0 ? 0x7F : 0xFF
            value = min(abs(value), muClip) + (muBias >> 2)
            let segment = segment(value, first: 0x3F)
            if segment >= 8 { return UInt8(0x7F ^ mask) }
            return UInt8(((segment << 4) | ((value >> (segment + 1)) & 0x0F)) ^ mask)
        case .a:
            value >>= 3
            let mask = value < 0 ? 0x55 : 0xD5
            if value < 0 { value = -value - 1 }
            let segment = segment(value, first: 0x1F)
            if segment >= 8 { return UInt8(0x7F ^ mask) }
            let low = segment < 2 ? (value >> 1) & 0x0F : (value >> segment) & 0x0F
            return UInt8(((segment << 4) | low) ^ mask)
        }
    }

    public static func decode(_ code: UInt8, law: G711Law) -> Int16 {
        law == .mu ? decodeMuLaw(code) : decodeALaw(code)
    }

    /// One µ-law byte as a 16-bit sample
    public static func decodeMuLaw(_ byte: UInt8) -> Int16 {
        let value = ~byte
        let magnitude = ((Int(value & 0x0F) << 3) + muBias) << Int((value >> 4) & 0x07)
        return Int16(value & 0x80 != 0 ? muBias - magnitude : magnitude - muBias)
    }

    /// One A-law byte as a 16-bit sample
    public static func decodeALaw(_ byte: UInt8) -> Int16 {
        let value = byte ^ 0x55
        let exponent = Int((value >> 4) & 0x07)
        var magnitude = (Int(value & 0x0F) << 4) + 8
        if exponent != 0 { magnitude = (magnitude + 0x100) << (exponent - 1) }
        return Int16(value & 0x80 != 0 ? magnitude : -magnitude)
    }

    /// A payload of one law as the other; as it is when the camera takes what it was given
    public static func transcode(_ payload: Data, from: G711Law, to: G711Law) -> Data {
        if from == to { return payload }
        return Data(payload.map { encode(decode($0, law: from), law: to) })
    }

    /// The segment of a magnitude: the first end (`first`, doubling with a 1 bit) it does not exceed, 8 past the last
    private static func segment(_ value: Int, first: Int) -> Int {
        var end = first
        for index in 0..<8 {
            if value <= end { return index }
            end = end * 2 + 1
        }
        return 8
    }
}
