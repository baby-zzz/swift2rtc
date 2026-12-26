import Foundation

/// The MPEG-TS a Tapo camera's speaker takes, byte for byte as go2rtc's muxer writes it (pkg/mpegts, MIT License, Copyright
/// (c) 2022 Alexey Khit): a PAT (program 1 → PMT on PID 0x1000), a PMT (no PCR: PID 0x1FFF; one stream of type 0x90, Tapo's
/// G.711 A-law, on PID 0x100), each in one packet padded with zeros; then one PES per audio part (stream id 0xC0, PTS only),
/// split into 188-byte packets, the last one filled with an adaptation field of zeros. The PTS starts at 0 and advances by
/// the sample count (go2rtc's quirk, which the camera accepts); the continuity counter counts the PES packets.
struct TapoMPEGTS {
    static let packet = 188
    private static let payload = packet - 4
    private static let audioPID = 0x100
    private static let pmtPID = 0x1000

    private var counter: UInt8 = 0
    private var pts: UInt64 = 0

    /// PAT and PMT: the first part of a talk session
    static let header: Data = psi(pid: 0, table: 0x00, content: [0x00, 0x01, 0xE0 | UInt8(pmtPID >> 8), UInt8(pmtPID & 0xFF)])
        + psi(pid: pmtPID, table: 0x02, content: [0xFF, 0xFF, 0xF0, 0x00, 0x90, 0xE0 | UInt8(audioPID >> 8), UInt8(audioPID & 0xFF), 0xF0, 0x00])

    /// The packets of one PES with `pcma` (A-law bytes, one per sample)
    mutating func audio(_ pcma: Data) -> Data {
        let unit = Self.pes(pts: pts, payload: pcma)
        pts = (pts + UInt64(pcma.count)) & ((1 << 33) - 1)
        var out = Data()
        var offset = 0
        while offset < unit.count {
            let remaining = unit.count - offset
            let pid = (offset == 0 ? 0x4000 : 0) | Self.audioPID
            out.append(contentsOf: [0x47, UInt8(pid >> 8), UInt8(pid & 0xFF)])
            if remaining < Self.payload {
                // An adaptation field of zeros before the last bytes
                let stuffing = Self.payload - 1 - remaining
                out.append(contentsOf: [0x30 | counter, UInt8(stuffing)])
                out.append(Data(count: stuffing))
                out.append(contentsOf: unit[offset...])
                offset += remaining
            } else {
                out.append(0x10 | counter)
                out.append(contentsOf: unit[offset..<(offset + Self.payload)])
                offset += Self.payload
            }
            counter = (counter + 1) & 0x0F
        }
        return out
    }

    /// One packet with a PSI section (table id, section length, id 1, version 0 current, section 0/0, `content`, CRC)
    private static func psi(pid: Int, table: UInt8, content: [UInt8]) -> Data {
        let length = 5 + content.count + 4
        let section: [UInt8] = [table, 0xB0 | UInt8(length >> 8), UInt8(length & 0xFF), 0x00, 0x01, 0xC1, 0x00, 0x00] + content
        let crc = crc32(section)
        var packet: [UInt8] = [0x47, 0x40 | UInt8(pid >> 8), UInt8(pid & 0xFF), 0x10, 0x00] + section
        packet += [24, 16, 8, 0].map { UInt8((crc >> $0) & 0xFF) }
        packet += [UInt8](repeating: 0, count: Self.packet - packet.count)
        return Data(packet)
    }

    /// PES header with the PTS only (`80 80 05`), then the payload
    private static func pes(pts: UInt64, payload: Data) -> Data {
        let length = 3 + 5 + payload.count
        var header: [UInt8] = [0x00, 0x00, 0x01, 0xC0, UInt8((length >> 8) & 0xFF), UInt8(length & 0xFF), 0x80, 0x80, 0x05]
        header.append(0x20 | UInt8((pts >> 29) & 0x0E) | 1)
        header.append(UInt8((pts >> 22) & 0xFF))
        header.append(UInt8((pts >> 14) & 0xFE) | 1)
        header.append(UInt8((pts >> 7) & 0xFF))
        header.append(UInt8((pts << 1) & 0xFE) | 1)
        return Data(header) + payload
    }

    /// CRC-32/MPEG-2: polynomial 0x04C11DB7, initial 0xFFFFFFFF, not reflected, no final XOR
    static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc ^= UInt32(byte) << 24
            for _ in 0..<8 { crc = crc & 0x8000_0000 != 0 ? (crc << 1) ^ 0x04C1_1DB7 : crc << 1 }
        }
        return crc
    }
}
