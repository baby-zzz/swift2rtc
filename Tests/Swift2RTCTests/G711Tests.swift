import Foundation
import Testing
@testable import Swift2RTCCore

/// Digests of every value from an independent implementation
struct G711Tests {
    @Test func everySampleEncodesAsAlawAsTheReference() {
        let samples = (Int(Int16.min)...Int(Int16.max)).map { Int16($0) }
        #expect(sha256Hex(Data(samples.map { G711.encode($0, law: .a) })) == "38488f6fd710f4686360edc4d38639f96c491595ef93f8eb8d62d5e07ca6ce7b")
    }

    @Test func muLawMatchesG711cAtItsEndsAndRoundTripsEveryCode() {
        #expect(G711.encode(0, law: .mu) == 0xFF)
        #expect(G711.encode(.max, law: .mu) == 0x80)
        #expect(G711.encode(.min, law: .mu) == 0x00)
        for code in 0...255 {
            for law in [G711Law.mu, .a] {
                let linear = G711.decode(UInt8(code), law: law)
                #expect(G711.decode(G711.encode(linear, law: law), law: law) == linear)
            }
        }
    }

    @Test func transcodesBetweenTheLawsAndLeavesItsOwnAlone() {
        let all = Data((0..<256).map { UInt8($0) })
        #expect(sha256Hex(G711.transcode(all, from: .mu, to: .a)) == "a511897e1e42589f5c11a56615e0c29db268e20f82ee5cb81d7c42f812fe8f17")
        #expect(sha256Hex(G711.transcode(all, from: .a, to: .mu)) == "29fe089f9333915612c7283f92586f175e6e9ff5819768e9545c11c87e5bea54")
        #expect(G711.transcode(all, from: .a, to: .a) == all)
    }
}
